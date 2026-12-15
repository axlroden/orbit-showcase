// Usage: node patch.mjs <.next dir>
// Patches the OTP form (LoginOTP) in the client chunk and the SSR chunk:
//  1. a hidden read-only username input before the code field, so the password
//     manager links the one-time code to the login it filled;
//  2. inputMode=numeric + pattern=[0-9]* on the code input (iOS number pad).
// Exits 1 unless at least one client chunk and one server chunk were patched.
import fs from "node:fs";
import path from "node:path";

const root = process.argv[2];
if (!root) { console.error("usage: patch.mjs <.next dir>"); process.exit(2); }

// Minified names (r, t, b...) differ per chunk, so they are captured.
const RE = new RegExp(
  String.raw`\(0,(\w+)\.jsx\)\("div",\{className:"mt-4",children:\(0,\w+\.jsx\)\((\w+)\.TextInput,\{type:"text",autoFocus:!0,` +
  String.raw`(\.\.\.\w+\("code",\{required:\w+\("verify\.required\.code"\)\}\)),label:(\w+\("verify\.labels\.code"\)),autoComplete:"one-time-code","data-testid":"code-text-input"\}\)\}\)`,
  "g");
// The component destructures the props as `loginName:<v>`.
const LOGIN = /function\(\{host:\w+,loginName:(\w+),sessionId:/;

const SR = '{position:"absolute",width:"1px",height:"1px",overflow:"hidden",clip:"rect(0,0,0,0)",whiteSpace:"nowrap"}';
const hits = { static: 0, server: 0 };

function* walk(d) {
  for (const e of fs.readdirSync(d, { withFileTypes: true })) {
    const p = path.join(d, e.name);
    if (e.isDirectory()) yield* walk(p);
    else if (p.endsWith(".js")) yield p;
  }
}

for (const sub of ["static", "server"]) {
  for (const f of walk(path.join(root, sub))) {
    const s = fs.readFileSync(f, "utf8");
    if (!s.includes('autoComplete:"one-time-code"')) continue;
    const m = LOGIN.exec(s);
    const n = [...s.matchAll(RE)].length;
    if (n === 0) continue;
    if (n !== 1 || !m) { console.error(`${f}: ${n} OTP matches, loginName prop ${m ? "found" : "NOT found"}`); process.exit(1); }
    const out = s.replace(RE, (_, jsx, ti, reg, label) =>
      `(0,${jsx}.jsxs)(${jsx}.Fragment,{children:[` +
      `(0,${jsx}.jsx)("input",{type:"text",name:"username",autoComplete:"username",value:${m[1]}??"",readOnly:!0,tabIndex:-1,"aria-hidden":"true",style:${SR}}),` +
      `(0,${jsx}.jsx)("div",{className:"mt-4",children:(0,${jsx}.jsx)(${ti}.TextInput,{type:"text",inputMode:"numeric",pattern:"[0-9]*",autoFocus:!0,${reg},label:${label},autoComplete:"one-time-code","data-testid":"code-text-input"})})]})`);
    fs.writeFileSync(f, out);
    hits[sub]++;
    console.log(`patched ${f}`);
  }
}
if (!hits.static || !hits.server) {
  console.error(`OTP patch did not apply (client chunks ${hits.static}, server chunks ${hits.server}); upstream changed the bundle`);
  process.exit(1);
}
