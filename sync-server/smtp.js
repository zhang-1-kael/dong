"use strict";
// 零依赖 SMTP 发信。支持两种连接方式：
//   - 465 隐式 TLS（QQ / 163 常用）
//   - 587 明文 + STARTTLS 升级（Outlook / Microsoft 365、Gmail 常用）
//
// 只引 node:tls / node:net / node:crypto，不装第三方包。

const tls = require("node:tls");
const net = require("node:net");
const crypto = require("node:crypto");

const TIMEOUT = 30_000;

function b64(s) {
  return Buffer.from(s, "utf8").toString("base64");
}

/// 中文主题必须做 RFC 2047 编码，否则收件端会显示乱码
function encodeHeader(s) {
  if (/^[\x20-\x7E]*$/.test(s)) return s;
  return `=?UTF-8?B?${b64(s)}?=`;
}

/// base64 正文按 76 字符折行（RFC 2045）
function wrap76(s) {
  return s.replace(/(.{76})/g, "$1\r\n");
}

/// SMTP 响应可能是多行：250-xxx / 250-yyy / 250 zzz
/// 只有最后一行是「三位码 + 空格」时才算收完
function isComplete(buf) {
  if (!buf.endsWith("\r\n")) return false;
  const lines = buf.slice(0, -2).split("\r\n");
  const last = lines[lines.length - 1] || "";
  return /^\d{3} /.test(last);
}

function statusOf(resp) {
  return Number(String(resp).slice(0, 3));
}

/// RFC 6066：IP 不能当 SNI，只有域名才设 servername
function isIPAddress(host) {
  return /^\d{1,3}(\.\d{1,3}){3}$/.test(host);
}

function withSNI(host, base) {
  if (!isIPAddress(host)) base.servername = host;
  return base;
}

function connectTLS(host, port, insecure) {
  return new Promise((resolve, reject) => {
    const opts = withSNI(host, { host, port, rejectUnauthorized: !insecure });
    const sock = tls.connect(opts, () => resolve(sock));
    sock.setTimeout(TIMEOUT);
    sock.once("error", reject);
    sock.once("timeout", () => reject(new Error("连接邮件服务器超时")));
  });
}

function connectPlain(host, port) {
  return new Promise((resolve, reject) => {
    const sock = net.connect({ host, port }, () => resolve(sock));
    sock.setTimeout(TIMEOUT);
    sock.once("error", reject);
    sock.once("timeout", () => reject(new Error("连接邮件服务器超时")));
  });
}

/// 把已经建立的明文连接升级成 TLS（STARTTLS 之后）
function upgradeToTLS(raw, host, insecure) {
  return new Promise((resolve, reject) => {
    const opts = withSNI(host, { socket: raw, rejectUnauthorized: !insecure });
    const sock = tls.connect(opts, () => resolve(sock));
    sock.setTimeout(TIMEOUT);
    sock.once("error", reject);
    sock.once("timeout", () => reject(new Error("升级 TLS 超时")));
  });
}

/// 把 socket 包成「读一条完整响应」的函数
function makeReader(sock) {
  let buf = "";
  let pending = null;
  let failure = null;

  const flush = () => {
    if (!pending) return;
    if (!isComplete(buf)) return;
    const out = buf;
    buf = "";
    const p = pending;
    pending = null;
    p.resolve(out);
  };

  sock.on("data", (d) => {
    buf += d.toString("utf8");
    flush();
  });
  sock.on("error", (e) => {
    failure = e;
    if (pending) {
      const p = pending;
      pending = null;
      p.reject(e);
    }
  });
  sock.on("close", () => {
    if (pending) {
      const p = pending;
      pending = null;
      p.reject(failure || new Error("邮件服务器提前断开"));
    }
  });

  return function read() {
    return new Promise((resolve, reject) => {
      if (failure) return reject(failure);
      pending = { resolve, reject };
      flush();
    });
  };
}

/// 发一封 HTML 邮件。
/// secure 不传时：465 走隐式 TLS，其它端口走 STARTTLS。
/// @returns {Promise<void>} 失败时抛错，由调用方转成用户可读文案
async function sendMail({
  host,
  port = 465,
  secure,
  user,
  pass,
  from,
  fromName,
  to,
  subject,
  html,
  insecure = false,
}) {
  const implicitTLS = secure === undefined ? Number(port) === 465 : !!secure;

  let sock = implicitTLS
    ? await connectTLS(host, port, insecure)
    : await connectPlain(host, port);
  let read = makeReader(sock);

  const write = (line) => sock.write(line);
  const cmd = async (line, want) => {
    write(line);
    const r = await read();
    const got = statusOf(r);
    if (got !== want) {
      throw new Error(`SMTP 期望 ${want} 实际 ${got}：${String(r).trim().slice(0, 120)}`);
    }
    return r;
  };

  try {
    const hello = await read();
    if (statusOf(hello) !== 220) {
      throw new Error(`SMTP 握手失败：${String(hello).trim().slice(0, 120)}`);
    }

    const hostName = "dong.local";
    await cmd(`EHLO ${hostName}\r\n`, 250);

    // 587：明文连接后立刻升级，升级完重新 EHLO
    if (!implicitTLS) {
      await cmd("STARTTLS\r\n", 220);
      sock = await upgradeToTLS(sock, host, insecure);
      read = makeReader(sock);
      await cmd(`EHLO ${hostName}\r\n`, 250);
    }

    // AUTH LOGIN：用户名、密码各来一轮 base64
    await cmd("AUTH LOGIN\r\n", 334);
    await cmd(b64(user) + "\r\n", 334);
    await cmd(b64(pass) + "\r\n", 235);

    await cmd(`MAIL FROM:<${from}>\r\n`, 250);
    await cmd(`RCPT TO:<${to}>\r\n`, 250);
    await cmd("DATA\r\n", 354);

    const msgId = `<${crypto.randomUUID()}@${host}>`;
    const headers = [
      `From: ${fromName ? encodeHeader(fromName) + " " : ""}<${from}>`,
      `To: <${to}>`,
      `Subject: ${encodeHeader(subject)}`,
      `Date: ${new Date().toUTCString()}`,
      `Message-ID: ${msgId}`,
      "MIME-Version: 1.0",
      "Content-Type: text/html; charset=utf-8",
      "Content-Transfer-Encoding: base64",
    ].join("\r\n");

    const body = wrap76(Buffer.from(html, "utf8").toString("base64"));
    write(headers + "\r\n\r\n" + body + "\r\n.\r\n");

    const queued = await read();
    if (statusOf(queued) !== 250) {
      throw new Error(`SMTP 投递被拒：${String(queued).trim().slice(0, 120)}`);
    }

    try {
      write("QUIT\r\n");
    } catch {
      /* 服务端可能已经关了，不影响已投递的结果 */
    }
  } finally {
    const current = sock;
    setTimeout(() => {
      try { current.destroy(); } catch { /* ignore */ }
    }, 50);
  }
}

module.exports = { sendMail };
