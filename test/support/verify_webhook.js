// Verifies a delivery with the off-the-shelf Standard Webhooks verifier.
//
//     node verify_webhook.js <secret> <headers as JSON> <body as base64>
const { Webhook } = require("standardwebhooks");

const [secret, headers, body] = process.argv.slice(2);

try {
  new Webhook(secret).verify(Buffer.from(body, "base64").toString("utf8"), JSON.parse(headers));
  process.stdout.write("verified");
} catch (error) {
  process.stdout.write(error.message);
  process.exit(1);
}
