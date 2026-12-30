// What a viewer sees when there is no film to show, and what a buyer sees around the payment.
const texts = {
  asleep: ["Not showing right now", "This film comes straight from its maker's computer, and that computer is offline. The film appears here when it is back.", true],
  busy: ["One moment", "Many people are watching. The film appears here as soon as there is room.", true],
  credit: ["Not showing right now", "Tell the person who sent you the link that the film can't be reached.", false],
  paid: ["Thank you", "Your credit appears in the app in a few seconds. You can close this page.", false],
  shop: ["The shop is closed right now", "You were not charged. Try again in a few minutes.", false],
  account: ["This account is not here", "Open the shop from the app again.", false],
  missing: ["No film here", "The link may be incomplete, or the film was taken offline.", false],
};

export function message(code) {
  const [title, line, comesBack] = texts[code] ?? ["Something went wrong", "Try again in a minute.", false];
  return `<!doctype html>
<html lang="en">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex">
<meta name="theme-color" content="#0b0b0d">
<meta http-equiv="content-security-policy" content="default-src 'none'; style-src 'unsafe-inline'${comesBack ? "; script-src 'unsafe-inline'" : ""}">
<title>${title}</title>
<style>
  body { margin: 0; min-height: 100vh; min-height: 100dvh; display: grid; place-items: center; background: #0b0b0d; color: #f4f1ea; font: 16px/1.5 system-ui, sans-serif }
  main { max-width: 25rem; padding: 32px; text-align: center }
  h1 { margin: 0 0 10px; font-size: 28px; line-height: 1.15; letter-spacing: -.02em }
  p { margin: 0; color: #a9a6a0; text-wrap: balance }
</style>
<main><h1>${title}</h1><p>${line}</p></main>${comesBack ? "\n<script>setTimeout(() => location.reload(), 15000)</script>" : ""}
</html>
`;
}
