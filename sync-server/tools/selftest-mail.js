"use strict";
// 邮箱发信自测：验证「这个发信通道能不能真的发出信」。
//
// 用法（推荐双击工作区根目录的「测试邮箱发信.command」，它会引导你输入）：
//   MAIL_SMTP_USER=... MAIL_SMTP_PASS=... node selftest-mail.js [收件地址]
//
// 支持三种通道，host/port 由环境变量给：
//   Brevo   smtp-relay.brevo.com:587   user=SMTP登录名  pass=SMTP Key
//   163     smtp.163.com:465           user=邮箱地址    pass=客户端授权码
//   QQ      smtp.qq.com:465            user=邮箱地址    pass=16位授权码
//
// 发件人地址默认等于登录名；Brevo 的登录名可能不是邮箱，用 MAIL_FROM 单独指定。

const path = require("node:path");
const smtp = require(path.join(__dirname, "..", "smtp.js"));

const host = String(process.env.MAIL_SMTP_HOST || "smtp.qq.com").trim();
const port = Number(process.env.MAIL_SMTP_PORT || 465);
const user = String(process.env.MAIL_SMTP_USER || "").trim();
/// 授权码复制时常常带空格，去掉
const pass = String(process.env.MAIL_SMTP_PASS || "").replace(/\s+/g, "");
const to = String(process.argv[2] || process.env.MAIL_TO || "").trim();
/// 发件人：默认用登录名，但 Brevo 登录名是 xxxx@smtp-brevo.com，不能当发件人
const from = String(process.env.MAIL_FROM || "").trim() || user;

if (!user || !pass) {
  console.error("缺少 MAIL_SMTP_USER 或 MAIL_SMTP_PASS");
  process.exit(2);
}
if (!to) {
  console.error("缺少收件地址");
  process.exit(2);
}
if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(from)) {
  console.error(`发件人地址不合法：${from}`);
  console.error("Brevo 请在环境变量里加 MAIL_FROM=你的邮箱地址");
  process.exit(2);
}

console.log(`服务器  ${host}:${port}`);
console.log(`发件人  ${from}`);
console.log(`收件人  ${to}`);
console.log("连接中…\n");

const stamp = new Date().toLocaleString("zh-CN");
const html = `
<div style="font-family:-apple-system,BlinkMacSystemFont,'PingFang SC',sans-serif;font-size:15px;color:#222;line-height:1.8">
  <p>这是一封 Dòng 发信自测邮件。</p>
  <p style="font-size:26px;font-weight:600;letter-spacing:5px;margin:20px 0">8 4 2 7 1 6</p>
  <p>如果你收到了这封信，说明这个发信通道可以正常发验证码。</p>
  <p style="color:#888;font-size:13px">发送时间：${stamp}</p>
</div>`;

smtp
  .sendMail({
    host,
    port,
    user,
    pass,
    from,
    fromName: "Dòng",
    to,
    subject: "Dòng 发信自测：842716",
    html,
  })
  .then(() => {
    console.log("✅ 已发送成功");
    console.log(`\n现在去 ${to} 的收件箱里找标题为「Dòng 发信自测：842716」的邮件。`);
    console.log("（收不到的话，先看垃圾箱 / 广告邮件文件夹）");
    console.log("\n下一步：把这 5 个变量填到服务端，然后重启服务：");
    console.log("  MAIL_PROVIDER=smtp");
    console.log(`  MAIL_SMTP_HOST=${host}`);
    console.log(`  MAIL_SMTP_PORT=${port}`);
    console.log(`  MAIL_SMTP_USER=${user}`);
    console.log("  MAIL_SMTP_PASS=你的密钥");
    if (from !== user) {
      console.log(`  MAIL_FROM=${from}`);
    }
  })
  .catch((e) => {
    console.error("❌ 发送失败：", e.message);
    console.error("\n常见原因：");
    console.error("  · 没在邮箱设置里开启 SMTP 服务");
    console.error("  · 填的是登录密码，不是授权码 / SMTP Key");
    console.error("  · 密钥复制时带了空格（脚本已自动去掉，手动填时注意）");
    console.error("  · Brevo：登录名和 SMTP Key 填反了，或发件人邮箱还没点验证链接");
    console.error("  · 刚开启 SMTP 后需要等几分钟才生效");
    process.exit(1);
  });
