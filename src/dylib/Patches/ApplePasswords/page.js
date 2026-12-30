// Runs inside an isolated JS world per allowed frame (hidden from page scripts).
// Finds login fields, asks Radian for a list to go below them, fills them in, and notices new passwords. The list isn't
// in the page, so nothing here can be seen, covered or clicked by it.
(send, onStop, on) => {
  if (globalThis.__rtPasswordsLoaded) return;
  globalThis.__rtPasswordsLoaded = true;

  const OTP_AUTOCOMPLETE = /one-time-code/i;
  const OTP_HINT = /\b(otp|one[\s-]?time|verification|2fa|mfa|sms[\s-]?code|auth[\s-]?code|security[\s-]?code|passcode)\b/i;
  const NONLOGIN_HINT =
    /\b(search|find|filter|query|lookup|tag|tags|mention|comment|reply|message|chat|post|caption|note|subject|topic|recipient|address|street|city|state|zip|postal|country|first[\s-]?name|last[\s-]?name|full[\s-]?name|company|title|url|website|coupon|promo|voucher|gift[\s-]?card|amount|quantity|qty|price|card[\s-]?number|cvv|cvc|expiry|account[\s-]?(?:number|no|holder)|routing|iban|invoice|order|tracking|keyword)\b/i;
  const LOGINISH =
    /log[\s_-]?in|sign[\s_-]?in|auth|session|sso|oauth|account|idp|passport|connexion|identifi|anmeld|einlogg|espace|compte|konto|cuenta|inicio[\s_-]?sesion/i;
  const LOGIN_ACTION =
    /\b(sign[\s-]?in|log[\s-]?in|continue|next|continuer|suivant|connexion|(?:se|me)[\s-]connecter|s['’]identifier|acc[eé]der|valider|weiter|anmelden|einloggen|siguiente|continuar|entrar|iniciar[\s-]sesi[oó]n|acceder|accedi|avanti|prosegui|volgende|doorgaan|inloggen|aanmelden|pr[oó]ximo)\b/i;
  const SUBMITY_LABEL =
    /\b(sign[\s-]?in|sign[\s-]?up|log[\s-]?in|register|create[\s-]?account|save|update|reset|confirm|done|set|apply|activate|enroll|finish|proceed|verify|join|change[\s-]?password|continue|next|submit)\b/i;
  const SUBMITY_ATTR = /pwd|passw|reset|submit|login|signin|confirm|continue|next|done|save|set|apply/i;
  const STRONG_IDENTITY_NAMES = new Set([
    "email", "emailAddress", "signInId", "loginId", "userId", "username", "userName", "loginName", "account", "passkey",
    "identifiant", "courriel", "benutzername", "usuario", "utente", "gebruikersnaam",
    "账号", "帐号", "账户", "登录账号", "登录名", "用户名", "邮箱", "手机号", "工号",
  ]);
  const TEXTLIKE_TYPES = ["text", "email", "tel", "number", ""];
  const LAST_AUTOFILL_TTL_MS = 5 * 60_000;
  const LAST_GENERATED_TTL_MS = 10 * 60_000;
  const SETTLE_MS = 120;

  const everPassword = new WeakSet();
  let lastAutofill = null;
  let lastGenerated = null;
  let lastSaveKey = "";
  let lastSaveAt = 0;
  let focusEventSeen = false;
  let edits = 0; // how often someone has typed

  // The field that has a list, or waits for one.
  let anchor = null;
  let offered = 0;
  let suggested = [];
  let isShown = false;
  let hasActive = false; // whether Return can be for the list
  let hasMoved = false;
  let settling = 0;
  let lastPlace = "";
  // The one something was chosen for, and what had been typed until then.
  let chosen = null;

  const tell = (message) => send(JSON.stringify(message));

  const toCamelCase = (value) =>
    String(value ?? "")
      .trim()
      .replace(/([a-z\d])([A-Z])/g, "$1 $2")
      .replace(/([A-Z]+)([A-Z][a-z])/g, "$1 $2")
      .replace(/[^a-zA-Z0-9\u4e00-\u9fff]+/g, " ")
      .split(/\s+/)
      .filter(Boolean)
      .map((part, idx) => {
        const lower = part.toLowerCase();
        return idx === 0 ? lower : lower[0].toUpperCase() + lower.slice(1);
      })
      .join("");

  const identityAttributeValues = (el) => {
    let labelText = "";
    try {
      if (el.labels?.length) labelText = Array.from(el.labels, (l) => l.textContent).join(" ");
      const lb = el.getAttribute("aria-labelledby");
      if (lb) {
        labelText += " " + lb.split(/\s+/).map((id) => el.ownerDocument.getElementById(id)?.textContent || "").join(" ");
      }
    } catch {}
    return [el.name, el.id, el.getAttribute("aria-label"), el.placeholder, el.getAttribute("autocomplete"), labelText].filter(Boolean);
  };

  const attrBlob = (el) => identityAttributeValues(el).join(" ");
  const normalizedIdentityNames = (el) => identityAttributeValues(el).map(toCamelCase).filter(Boolean);

  const isOtpField = (el) => {
    const ac = el.getAttribute("autocomplete") || "";
    if (OTP_AUTOCOMPLETE.test(ac)) return true;
    const max = parseInt(el.getAttribute("maxlength") || "0", 10);
    if (el.inputMode === "numeric" && max === 1) return true;
    return OTP_HINT.test(attrBlob(el));
  };

  const isPasswordField = (el) => el instanceof HTMLInputElement && el.type === "password";

  const isPasswordish = (el) => {
    if (!(el instanceof HTMLInputElement)) return false;
    if (el.type === "password" || everPassword.has(el)) return true;
    const t = (el.type || "text").toLowerCase();
    if (!["text", ""].includes(t)) return false;
    const ac = (el.getAttribute("autocomplete") || "").toLowerCase();
    if (ac.includes("password")) return true;
    return /passw|pwd/i.test(attrBlob(el));
  };

  const isSearchOrComboField = (el) => {
    const role = (el.getAttribute("role") || "").toLowerCase();
    if (role === "searchbox" || role === "combobox") return true;
    if ((el.type || "").toLowerCase() === "search") return true;
    if ((el.getAttribute("enterkeyhint") || "").toLowerCase() === "search") return true;
    const aac = (el.getAttribute("aria-autocomplete") || "").toLowerCase();
    return aac === "list" || aac === "both" || aac === "inline";
  };

  const isVisible = (el) => {
    // Also not in something that's hidden or see-through.
    if (!el?.checkVisibility({ opacityProperty: true, visibilityProperty: true })) return false;
    const r = el.getBoundingClientRect();
    return r.width >= 4 && r.height >= 4 && parseFloat(getComputedStyle(el).opacity) >= 0.1;
  };

  const isSupportedCredentialPage = () => {
    const host = location.hostname.toLowerCase();
    const localDev =
      host === "localhost" || host === "127.0.0.1" || host === "[::1]" || host.endsWith(".localhost") || host.endsWith(".test");
    return location.protocol === "https:" || (location.protocol === "http:" && localDev);
  };

  const isFillable = (el) => {
    if (!isVisible(el)) return false;
    const r = el.getBoundingClientRect();
    const vw = window.innerWidth || document.documentElement.clientWidth;
    const vh = window.innerHeight || document.documentElement.clientHeight;
    if (r.right <= 0 || r.bottom <= 0 || r.left >= vw || r.top >= vh) {
      if (r.left < -1000 || r.top < -1000 || r.left > vw + 5000 || r.top > vh + 5000) return false;
    }
    return true;
  };

  const pageHasVisiblePassword = (field) => {
    if (Array.from(document.querySelectorAll('input[type="password"]')).some(isVisible)) return true;
    const root = field?.getRootNode?.();
    if (root && root !== document && root.querySelectorAll) {
      return Array.from(root.querySelectorAll('input[type="password"]')).some(isVisible);
    }
    return false;
  };

  const hasStrongIdentitySignal = (el) => {
    const t = (el.type || "text").toLowerCase();
    const ac = (el.getAttribute("autocomplete") || "").toLowerCase();
    if (ac.includes("username") || ac.includes("email") || ac.includes("webauthn")) return true;
    if (t === "email") return true;
    if (normalizedIdentityNames(el).some((name) => STRONG_IDENTITY_NAMES.has(name))) return true;
    const blob = attrBlob(el);
    if (!NONLOGIN_HINT.test(blob) && /\b(username|e-?mail(?:\s+address)?|user\s*id|login\s*id)\b/i.test(blob)) return true;
    return false;
  };

  const loginishContext = (el, scope = el.form || document) => {
    if (LOGINISH.test(location.hostname + location.pathname)) return true;
    if (el.form && LOGINISH.test(el.form.getAttribute("action") || "")) return true;
    return Array.from(scope.querySelectorAll("button, input[type=submit], input[type=button], [role=button]")).some((b) =>
      LOGIN_ACTION.test(b.textContent || b.value || "")
    );
  };

  const isUsernameField = (el) => {
    if (!(el instanceof HTMLInputElement)) return false;
    if (isOtpField(el) || isSearchOrComboField(el)) return false;
    const t = (el.type || "text").toLowerCase();
    if (!["text", "email", "tel", ""].includes(t)) return false;
    if (hasStrongIdentitySignal(el)) return true;
    if (NONLOGIN_HINT.test(attrBlob(el))) return false;
    return normalizedIdentityNames(el).some((name) => ["user", "login", "signin", "signIn", "loginId"].includes(name));
  };

  const isLoginField = (el) => {
    if (!isVisible(el)) return false;
    if (isPasswordField(el)) return true;
    if (!isUsernameField(el)) return false;
    const form = el.form;
    const ac = (el.getAttribute("autocomplete") || "").toLowerCase();
    if (ac.includes("username")) return true;
    if (form && Array.from(form.querySelectorAll("input")).some(isPasswordField)) return true;
    if (form && (form.getAttribute("autocomplete") || "").toLowerCase() === "off") return false;
    if (pageHasVisiblePassword(el)) return true;
    return hasStrongIdentitySignal(el) && loginishContext(el);
  };

  const loginStepScope = (el) => {
    if (el.form) return el.form;
    let node = el.parentElement;
    for (let depth = 0; node && node !== document.body && depth < 8; depth++, node = node.parentElement) {
      if (node.querySelector('button, input[type=submit], input[type=button], [role="button"]')) return node;
    }
    return null;
  };

  const isIdentifierFallbackField = (el) => {
    if (!(el instanceof HTMLInputElement) || !isVisible(el)) return false;
    if (isPasswordField(el) || isOtpField(el) || isSearchOrComboField(el)) return false;
    if (!TEXTLIKE_TYPES.includes((el.type || "text").toLowerCase())) return false;
    if (NONLOGIN_HINT.test(attrBlob(el))) return false;
    const scope = loginStepScope(el);
    if (!scope) return false;
    const boxes = Array.from(scope.querySelectorAll("input")).filter(
      (i) => TEXTLIKE_TYPES.includes((i.type || "text").toLowerCase()) && isVisible(i)
    );
    if (boxes.length > 3) return false;
    if (Array.from(scope.querySelectorAll("textarea")).some(isVisible)) return false;
    return loginishContext(el, scope);
  };

  const isOfferField = (el) => isLoginField(el) || isIdentifierFallbackField(el);

  const setValue = (el, value) => {
    const proto = el instanceof HTMLInputElement ? HTMLInputElement.prototype : HTMLTextAreaElement.prototype;
    const setter = Object.getOwnPropertyDescriptor(proto, "value")?.set;
    if (setter) setter.call(el, value);
    else el.value = value;
    el.dispatchEvent(new Event("input", { bubbles: true }));
    el.dispatchEvent(new Event("change", { bubbles: true }));
  };

  const domDistance = (a, b) => {
    const all = Array.from(document.querySelectorAll("input"));
    return all.indexOf(a) - all.indexOf(b);
  };

  const anchorPwField = (root) => {
    const scope = root && root.querySelectorAll ? root : document;
    const pws = Array.from(scope.querySelectorAll("input")).filter(isPasswordish);
    return pws.find(isVisible) || pws[0] || null;
  };

  const liveField = (field) => {
    if (!field || field.isConnected) return field;
    if (field.id) {
      const byId = document.getElementById(field.id);
      if (byId instanceof HTMLInputElement) return byId;
    }
    if (field.name) {
      const byName = document.querySelector(`input[name="${CSS.escape(field.name)}"]`);
      if (byName instanceof HTMLInputElement) return byName;
    }
    return anchorPwField(document) || field;
  };

  const fillCredentials = (username, password, anchor) => {
    const pool = new Set(document.querySelectorAll("input"));
    const root = anchor?.getRootNode?.();
    if (root && root !== document && root.querySelectorAll) {
      for (const i of root.querySelectorAll("input")) pool.add(i);
    }
    const inputs = Array.from(pool).filter(isFillable);
    let passwords = inputs.filter(isPasswordField);
    let usernames = inputs.filter(isUsernameField);

    const anchorForm = anchor && anchor.form;
    if (anchorForm) {
      const pwInForm = passwords.filter((p) => p.form === anchorForm);
      const userInForm = usernames.filter((u) => u.form === anchorForm);
      if (pwInForm.length) passwords = pwInForm;
      if (userInForm.length) usernames = userInForm;
    }

    let firstPw = passwords[0];
    if (anchor && passwords.length > 1) {
      firstPw = passwords.map((p) => ({ p, d: Math.abs(domDistance(anchor, p)) })).sort((a, b) => a.d - b.d)[0].p;
    }

    let userTarget = null;
    if (username) {
      if (anchor && isFillable(anchor) && (isUsernameField(anchor) || isIdentifierFallbackField(anchor))) {
        userTarget = anchor;
      } else if (usernames.length) {
        userTarget = usernames[0];
        if (firstPw) {
          const before = usernames.filter((u) => u.compareDocumentPosition(firstPw) & Node.DOCUMENT_POSITION_FOLLOWING);
          if (before.length) userTarget = before[before.length - 1];
        }
      }
    }

    let filled = false;
    if (userTarget) {
      setValue(userTarget, username);
      filled = true;
    }
    if (password && firstPw) {
      setValue(firstPw, password);
      everPassword.add(firstPw);
      filled = true;
    }
    return filled;
  };

  // What a password field is for: "new", "current", or "" if nothing says. `sure` is off when only the page around
  // it says so. The site's own hint wins, then what the field is called, then the form it's in.
  const NEW_WORDS = /\b(new|create|choose|nouveau|nouvelle|neues?|nuev[ao]|nov[ao]|nuov[ao]|nieuwe?|nytt?)\b|新/;
  const AGAIN_WORDS = /\b(confirm\w*|again|repeat|re ?type|re ?enter|re ?password|r[eé]p[eé]te\w*|wiederhol\w*|best[aä]tig\w*|repita|repetir|ripeti|conferma|herhaal|bevestig)\b|確認|确认|再/;
  const OLD_WORDS = /\b(current|old|existing|actuel|aktuell\w*|altes?|actual|atual|attuale|vecchia|huidig\w*)\b|旧|当前|現在/;
  const NEW_PLACE = /\b(sign ?up|register|registration|join|enroll|onboarding|(create|new) ?account|(reset|change|new|set|recover|update|forgot) ?(my |your )?(password|passwd|pwd))\b/;
  const NEW_BUTTON = /\b(sign ?up|register|join|create( an| your| my| new)* ?account|(reset|change|set|save|update|create)( your| my| new)* ?password)\b/;
  const words = (text) => String(text).replace(/([a-z\d])([A-Z])/g, "$1 $2").replace(/[\s_\-./]+/g, " ").toLowerCase();

  const passwordRole = (el) => {
    const hint = (el.getAttribute("autocomplete") || "").toLowerCase();
    if (hint.includes("new-password")) return { role: "new", sure: true };
    if (hint.includes("current-password")) return { role: "current", sure: true };
    const name = words(attrBlob(el));
    if (OLD_WORDS.test(name)) return { role: "current", sure: true };
    if (NEW_WORDS.test(name)) return { role: "new", sure: true };
    const scope = el.form || loginStepScope(el) || document;
    const others = Array.from(scope.querySelectorAll("input")).filter((i) => i !== el && isPasswordish(i) && isVisible(i));
    if (AGAIN_WORDS.test(name) && others.length) return { role: "new", sure: true };
    // Two or more: a new one and the same again, or the current one first.
    if (others.length) {
      const first = others.every((other) => el.compareDocumentPosition(other) & Node.DOCUMENT_POSITION_FOLLOWING);
      return first && others.length > 1 ? { role: "current", sure: false } : { role: "new", sure: false };
    }
    const buttons = Array.from(scope.querySelectorAll("button, input[type=submit], [role=button]")).filter(isVisible);
    const labels = buttons.map((button) => words(button.textContent || button.value || ""));
    if (scope !== document && labels.some((label) => NEW_BUTTON.test(label)) && !labels.some((label) => /\b(log|sign) ?in\b/.test(label)))
      return { role: "new", sure: false };
    if (NEW_PLACE.test(words(location.pathname))) return { role: "new", sure: false };
    return { role: "", sure: false };
  };

  const isNewPassword = (el) => isPasswordish(el) && passwordRole(el).role === "new";

  // Below n, each as likely as the others.
  const random = (n) => {
    const most = Math.floor(2 ** 32 / n) * n, box = new Uint32Array(1);
    do crypto.getRandomValues(box); while (box[0] >= most);
    return box[0] % n;
  };
  const oneOf = (set) => set[random(set.length)];

  const LOWER = "abcdefghijklmnopqrstuvwxyz", UPPER = LOWER.toUpperCase(), DIGIT = "0123456789";
  const SPECIAL = "-~!@#$%^&*_+=`|(){}[:;\"'<>,.?]";
  const CLASSES = { lower: LOWER, upper: UPPER, digit: DIGIT, special: SPECIAL, "ascii-printable": LOWER + UPPER + DIGIT + SPECIAL, unicode: LOWER + UPPER + DIGIT + SPECIAL };

  // What the site accepts, from Apple's passwordrules attribute and the ones every browser has.
  const rulesFor = (field) => {
    const rules = { min: Math.max(field.minLength, 0), max: field.maxLength > 0 ? field.maxLength : Infinity, repeats: Infinity, required: [], allowed: "" };
    const text = field.getAttribute("passwordrules") || "";
    for (const [, name, value] of text.matchAll(/([a-z-]+)\s*:\s*((?:\[[^\]]*\]+|[^;[])*)/gi)) {
      const number = parseInt(value, 10);
      switch (name.toLowerCase()) {
        case "minlength": if (number > 0) rules.min = Math.max(rules.min, number); break;
        case "maxlength": if (number > 0) rules.max = Math.min(rules.max, number); break;
        case "max-consecutive": if (number > 0) rules.repeats = number; break;
        case "required": case "allowed": {
          const set = (value.match(/\[[^\]]*\]+|[a-z-]+/gi) || [])
            .map((part) => (part[0] === "[" ? part.slice(1, -1) : CLASSES[part.toLowerCase()] || "")).join("");
          if (!set) break;
          if (name.toLowerCase() === "required") rules.required.push(set);
          rules.allowed += set;
        }
      }
    }
    return rules;
  };

  const accepts = (field, rules, password) => {
    if (password.length < rules.min || password.length > rules.max) return false;
    if (rules.allowed && [...password].some((c) => !rules.allowed.includes(c))) return false;
    if (rules.required.some((set) => ![...password].some((c) => set.includes(c)))) return false;
    if ([...password].some((c, i) => i >= rules.repeats && password.slice(i - rules.repeats, i) === c.repeat(rules.repeats))) return false;
    try { return !field.pattern || new RegExp(`^(?:${field.pattern})$`, "v").test(password); } catch { return true; }
  };

  // Like the ones Safari makes: three easy to read parts, with one capital and one number.
  const readablePassword = () => {
    const part = () => [0, 1, 0, 0, 1, 0].map((vowel) => oneOf(vowel ? "aeiouy" : "bcdfghjkmnpqrstvwxz"));
    const parts = [part(), part(), part()];
    const [a, b] = oneOf([[0, 5], [1, 0], [1, 5], [2, 0], [2, 5]]);
    parts[a][b] = oneOf(DIGIT);
    let c, d;
    do { c = random(3); d = random(6); } while (c === a && d === b);
    parts[c][d] = parts[c][d].toUpperCase();
    return parts.map((letters) => letters.join("")).join("-");
  };

  const mixedPassword = (rules, special) => {
    const keep = (set) => (special ? set : set.replace(/[^a-z\d]/gi, ""));
    const all = keep(rules.allowed || LOWER + UPPER + DIGIT + (special ? "-" : ""));
    const needed = [...rules.required.map(keep), LOWER, UPPER, DIGIT, ...(rules.allowed ? [] : ["-"])].map((set) => [...set].filter((c) => all.includes(c))).filter((set) => set.length);
    const length = Math.min(Math.max(special ? 20 : 16, rules.min), rules.max);
    const letters = needed.slice(0, length).map(oneOf);
    while (all && letters.length < length) letters.push(oneOf(all));
    for (let i = letters.length - 1; i > 0; i--) {
      const j = random(i + 1);
      [letters[i], letters[j]] = [letters[j], letters[i]];
    }
    return letters.join("");
  };

  const suggestPasswords = (field) => {
    const rules = rulesFor(field);
    const make = (how) => {
      for (let i = 0; i < 50; i++) { const password = how(); if (accepts(field, rules, password)) return password; }
      return null;
    };
    const plain = make(() => mixedPassword(rules, false));
    const strong = make(readablePassword) || make(() => mixedPassword(rules, true)) || plain;
    const found = [];
    if (strong) found.push({ label: "Use Strong Password", value: strong });
    if (plain && /[^a-z\d]/i.test(strong)) found.push({ label: "Without Special Characters", value: plain });
    return found;
  };

  const fillGeneratedPassword = (field, pw) => {
    field = liveField(field);
    const scope = field.form || loginStepScope(field) || document;
    for (const p of new Set([field, ...scope.querySelectorAll("input")])) {
      // The same again, but never where the current one goes.
      if (p !== field && (p.value || !isFillable(p) || !isNewPassword(p))) continue;
      setValue(p, pw);
      everPassword.add(p);
    }
    const record = { host: location.hostname, password: pw, at: Date.now() };
    lastGenerated = record;
    setTimeout(() => { if (lastGenerated === record) lastGenerated = null; }, LAST_GENERATED_TTL_MS);
  };

  const deepActiveElement = () => {
    let a = document.activeElement;
    while (a?.shadowRoot?.activeElement) a = a.shadowRoot.activeElement;
    return a;
  };

  const allInputs = (near) => {
    const root = near?.getRootNode?.();
    const inputs = Array.from(document.querySelectorAll("input"));
    return root && root !== document && root.querySelectorAll ? inputs.concat(...root.querySelectorAll("input")) : inputs;
  };

  const rememberFill = (username, password) => {
    const record = { host: location.hostname, username, password, at: Date.now() };
    lastAutofill = record;
    setTimeout(() => { if (lastAutofill === record) lastAutofill = null; }, LAST_AUTOFILL_TTL_MS);
  };

  // Codes from Passwords, Messages and Mail.
  const CARD_HINT = /\b(cvv|cvc|csc|card|credit|debit)\b/i;
  const WEAK_CODE_HINT = /\b(code|token|totp|authenticator|pin)\b/i;

  // "sure" for one that says it's for a code, "maybe" for one that could be, and otherwise "".
  const codeField = (el) => {
    if (!(el instanceof HTMLInputElement) || !isVisible(el) || el.readOnly || el.disabled) return "";
    const autocomplete = el.getAttribute("autocomplete") || "";
    if (OTP_AUTOCOMPLETE.test(autocomplete)) return "sure";
    const type = (el.type || "text").toLowerCase();
    const blob = words(attrBlob(el));
    if (!["text", "tel", "number"].includes(type) || /\bcc-/.test(autocomplete) || CARD_HINT.test(blob)) return "";
    if (isOtpField(el)) return "sure";
    const isShort = el.maxLength >= 4 && el.maxLength <= 8;
    const isNumeric = type !== "text" || ["numeric", "decimal"].includes(el.inputMode);
    return (isShort || isNumeric) && WEAK_CODE_HINT.test(blob) && !NONLOGIN_HINT.test(blob) ? "maybe" : "";
  };

  // In one field, or a digit in each of several.
  const fillCode = (field, code) => {
    if (field.maxLength === 1) {
      const boxes = allInputs(field).filter((i) => i.maxLength === 1 && i.form === field.form && isVisible(i));
      if (boxes.length < code.length) return false;
      const start = boxes.length === code.length ? 0 : Math.min(boxes.indexOf(field), boxes.length - code.length);
      [...code].forEach((digit, i) => { boxes[start + i].focus(); setValue(boxes[start + i], digit); });
    } else setValue(field, code);
    return true;
  };

  // Asking for a list.
  const place = (field) => {
    const r = field.getBoundingClientRect();
    const { offsetLeft = 0, offsetTop = 0, scale = 1 } = window.visualViewport ?? {};
    lastPlace = [r.left, r.top, r.width, r.height].join();
    return { rect: [(r.left - offsetLeft) * scale, (r.top - offsetTop) * scale, r.width * scale, r.height * scale], ratio: devicePixelRatio };
  };

  const close = () => {
    if (!anchor) return;
    clearTimeout(settling);
    settling = 0;
    anchor = null;
    isShown = false;
    tell({ type: "close" });
  };

  const isOfferable = (field) => field instanceof HTMLInputElement && isSupportedCredentialPage() && !!(codeField(field) || isOfferField(field));

  const offer = (field) => {
    const code = codeField(field);
    if (code && field.value) return close();
    const { role, sure } = !code && isPasswordish(field) ? passwordRole(field) : { role: "" };
    const wantsNew = role === "new" && !field.value;
    clearTimeout(settling);
    settling = 0;
    anchor = field;
    isShown = hasActive = hasMoved = false;
    suggested = wantsNew ? suggestPasswords(field) : [];
    tell({
      type: "offer", number: ++offered, suggested, isCode: !!code,
      isSure: code ? code === "sure" : isLoginField(field),
      wantsOnlyNew: wantsNew && sure, // a saved one is no use where a new one goes
      hasPasswordField: isPasswordField(field) || allInputs(field).some((i) => isPasswordField(i) && isFillable(i)),
      ...place(field),
    });
  };

  // What Radian says back.
  on("list", (list) => {
    if (list.number !== offered) return;
    if (list.isShown && !anchor) anchor = chosen?.field?.isConnected ? chosen.field : null; // why it couldn't be filled in
    isShown = list.isShown && !!anchor;
    hasActive = list.hasActive;
    if (list.isOver) anchor = null;
  });

  on("chosen", ({ number }) => {
    if (number !== offered) return;
    chosen = { field: anchor, edits };
    anchor = null;
    isShown = false;
  });

  // Not if someone has typed something since. Touch ID can take a while.
  const fill = (host, how) => {
    const field = liveField(chosen?.field || deepActiveElement());
    if (!isSupportedCredentialPage() || location.hostname.toLowerCase() !== host || (chosen && chosen.edits !== edits)) return tell({ type: "filled", ok: true });
    tell({ type: "filled", ok: !!field && how(field) });
  };

  on("fill", ({ username, password, host }) => fill(host, (field) => {
    const filled = fillCredentials(username, password, field);
    if (filled) rememberFill(username, password);
    return filled;
  }));

  on("code", ({ code, host }) => fill(host, (field) => field.isConnected && fillCode(field, code)));

  on("name", ({ username }) => {
    const field = liveField(chosen?.field);
    if (!field) return;
    setValue(field, username);
    rememberFill(username, "");
  });

  on("use", ({ index }) => {
    if (chosen?.field && suggested[index]) fillGeneratedPassword(chosen.field, suggested[index].value);
  });

  // There's something new to suggest, or it's unlocked.
  on("again", () => {
    const field = deepActiveElement();
    if (isOfferable(field) && !field.value) offer(field);
  });

  on("unlocked", () => {
    const field = liveField(chosen?.field) || deepActiveElement();
    if (!isOfferable(field)) return;
    if (field === deepActiveElement()) offer(field);
    else field.focus(); // which asks for it
  });

  // Resolve the login <input> associated with a clicked element (handles floating <label> and wrapper <div>s like Instagram).
  const fieldForTarget = (target) => {
    if (target instanceof HTMLInputElement) return target;
    if (!(target instanceof Element)) return null;
    const label = target.closest("label");
    if (label?.control instanceof HTMLInputElement) return label.control;
    if (anchor && target.contains(anchor)) return anchor;
    // Sibling floating label inside the same small input wrapper.
    const parent = target.parentElement;
    if (parent) {
      const inputs = parent.querySelectorAll("input");
      if (inputs.length === 1 && inputs[0] instanceof HTMLInputElement) return inputs[0];
    }
    return null;
  };

  // Focus, keyboard, mouse, and scroll handlers.
  const onFocusIn = (e) => {
    focusEventSeen = true;
    const field = e.composedPath()[0];
    if (!(field instanceof HTMLInputElement)) return;
    if (field.type === "password") everPassword.add(field);
    if (anchor === field || !isOfferable(field)) return;
    const v = (field.value || "").trim();
    if (v && lastAutofill && lastAutofill.host === location.hostname && Date.now() - lastAutofill.at < 8000 &&
        (v === lastAutofill.username || v === lastAutofill.password)) return close();
    offer(field);
  };

  const offerFocused = () => onFocusIn({ composedPath: () => [deepActiveElement()] });

  // Out of the way for people who type their own, and back if they clear it. Typing a name looks for it.
  const onInput = (e) => {
    const field = e.composedPath()[0];
    if (!e.isTrusted || !(field instanceof HTMLInputElement)) return;
    edits++;
    if (!field.value) {
      if (isOfferable(field)) offer(field);
    } else if (anchor === field) {
      if (codeField(field) || isPasswordish(field)) close();
      else {
        hasMoved = false;
        tell({ type: "typed", text: field.value });
      }
    }
  };

  const onKeyDown = (e) => {
    if (!e.isTrusted || e.isComposing) return;
    const field = e.composedPath()[0];
    const isArrow = (e.key === "ArrowDown" || e.key === "ArrowUp") && !(e.metaKey || e.altKey || e.ctrlKey || e.shiftKey);
    if (!isShown) {
      if (e.key === "ArrowDown" && isArrow && !anchor && isOfferable(field)) offer(field);
    } else if (e.key === "Escape") {
      close();
      e.preventDefault();
      e.stopPropagation();
    } else if (field === anchor && isArrow) {
      hasMoved = hasActive = true;
      tell({ type: "key", key: e.key });
      e.preventDefault();
    } else if (field === anchor && e.key === "Enter") {
      if (hasActive && (hasMoved || !anchor.value)) {
        // Not even onEnterKey: this isn't sending the form.
        e.preventDefault();
        e.stopImmediatePropagation();
        tell({ type: "key", key: "Enter" });
      } else close();
    }
  };

  const onFocusOut = (e) => {
    if (e.composedPath()[0] === anchor) close();
  };

  const onMouseDown = (e) => {
    if (anchor && fieldForTarget(e.composedPath()[0]) !== anchor) close();
  };

  const onFieldClick = (e) => {
    if (!e.isTrusted) return;
    const field = fieldForTarget(e.composedPath()[0]);
    if (field && field !== anchor) setTimeout(() => { if (deepActiveElement() === field) offerFocused(); }, 0);
  };

  // The list goes away while the field moves, and comes back where it ends up.
  const onMove = () => {
    if (!anchor || !(isShown || settling)) return;
    const r = anchor.getBoundingClientRect();
    if ([r.left, r.top, r.width, r.height].join() === lastPlace) return;
    if (isShown) tell({ type: "hide" });
    isShown = false;
    clearTimeout(settling);
    settling = setTimeout(() => {
      settling = 0;
      if (!anchor) return;
      const { top, bottom } = anchor.getBoundingClientRect();
      if (bottom <= 0 || top >= innerHeight || !isVisible(anchor)) return close();
      tell({ type: "place", ...place(anchor) });
    }, SETTLE_MS);
  };

  // Submit detection -> native Apple Passwords Save/Update sheet.
  const isSubmitControl = (el) => {
    if (!(el instanceof Element)) return false;
    const tag = el.tagName.toLowerCase();
    const type = (el.getAttribute("type") || "").toLowerCase();
    if ((tag === "button" || tag === "input") && type === "submit") return true;
    const attrs = `${el.getAttribute("name") || ""} ${el.id || ""}`;
    if (tag === "button" && (type === "" || type === "button")) {
      return SUBMITY_LABEL.test(el.textContent || el.value || "") || SUBMITY_ATTR.test(attrs);
    }
    if (tag === "input" && type === "button") {
      return SUBMITY_LABEL.test(el.value || "") || SUBMITY_ATTR.test(attrs);
    }
    if ((el.getAttribute("role") || "").toLowerCase() === "button" || tag === "a") {
      return SUBMITY_LABEL.test(el.textContent || attrBlob(el) || "");
    }
    return false;
  };

  const collectSubmittedCredentials = (scope) => {
    const root = scope && scope.querySelectorAll ? scope : document;
    const inputs = Array.from(root.querySelectorAll("input"));
    const pws = inputs.filter((i) => isPasswordish(i) && i.value && isFillable(i));
    if (!pws.length) return null;
    let password = pws[pws.length - 1].value;
    const counts = new Map();
    for (const p of pws) counts.set(p.value, (counts.get(p.value) || 0) + 1);
    const dup = [...counts.entries()].find(([, n]) => n >= 2);
    const marked = pws.find((p) => (p.getAttribute("autocomplete") || "").toLowerCase().includes("new-password"));
    if (dup) password = dup[0];
    else if (marked) password = marked.value;
    const firstPw = pws[0];
    const before = (el) => el.compareDocumentPosition(firstPw) & Node.DOCUMENT_POSITION_FOLLOWING;
    const pwValues = new Set(pws.map((p) => p.value));
    const usable = (i) => !isPasswordish(i) && !pwValues.has(i.value.trim());

    const strict = inputs.filter((i) => isUsernameField(i) && i.value && isFillable(i) && usable(i));
    const strictBefore = strict.filter(before);
    let userEl = strictBefore.length ? strictBefore[strictBefore.length - 1] : strict[0] || null;

    if (!userEl) {
      const looksLikeUsername = (v) => {
        v = (v || "").trim();
        if (v.length < 3) return false;
        if (/^\d+$/.test(v) && v.length < 6) return false;
        return true;
      };
      const guess = inputs.filter((i) => {
        if (!i.value || !isFillable(i) || !usable(i)) return false;
        if (isOtpField(i) || isSearchOrComboField(i)) return false;
        const t = (i.type || "text").toLowerCase();
        if (!["text", "email", "tel", ""].includes(t)) return false;
        if (NONLOGIN_HINT.test(attrBlob(i))) return false;
        return looksLikeUsername(i.value) && before(i);
      });
      userEl = guess.length ? guess[guess.length - 1] : null;
    }
    return { username: (userEl?.value || "").trim(), password, allPasswords: pws.map((p) => p.value) };
  };

  const maybeOfferSave = (scope) => {
    if (!isSupportedCredentialPage()) return;
    const cred = collectSubmittedCredentials(scope);
    if (!cred || !cred.password) return;
    const genPw = lastGenerated && Date.now() - lastGenerated.at < LAST_GENERATED_TTL_MS ? lastGenerated.password : null;
    const generated = !!genPw && cred.allPasswords.includes(genPw);
    const savePassword = generated ? genPw : cred.password;

    if (!generated && lastAutofill && lastAutofill.host === location.hostname && lastAutofill.password === cred.password &&
        Date.now() - lastAutofill.at < LAST_AUTOFILL_TTL_MS) {
      return;
    }
    const key = `${location.hostname} ${cred.username || "(no username)"}`;
    const now = Date.now();
    if (key === lastSaveKey && now - lastSaveAt < 15000) return;
    lastSaveKey = key;
    lastSaveAt = now;

    const root = scope && scope.querySelectorAll ? scope : document;
    const pwInputs = Array.from(root.querySelectorAll("input")).filter((i) => isPasswordish(i) && isFillable(i));
    const newPwCtx =
      generated || cred.allPasswords.length >= 2 || pwInputs.some(isNewPassword);

    send(JSON.stringify({ type: "resolveSave", username: cred.username, password: savePassword, generated, newPwCtx }));
  };

  const onSubmit = (e) => {
    if (!e.isTrusted) return;
    close();
    maybeOfferSave(e.target);
  };

  const onClick = (e) => {
    if (!e.isTrusted || !(e.target instanceof Element)) return;
    const ctrl = e.target.closest('button, input[type=submit], input[type=button], [role="button"], a');
    if (isSubmitControl(ctrl)) maybeOfferSave(ctrl.form || document);
  };

  const onEnterKey = (e) => {
    if (!e.isTrusted || e.key !== "Enter") return;
    const t = e.target;
    if (t instanceof HTMLInputElement && (isPasswordField(t) || isUsernameField(t))) {
      close();
      maybeOfferSave(t.form || document);
    }
  };

  const listeners = new AbortController();
  const listen = (target, name, handler) => target.addEventListener(name, handler, { capture: true, signal: listeners.signal });
  listen(window, "focus", (e) => { if (e.target === window) setTimeout(offerFocused, 0); });
  listen(window, "resize", onMove);
  listen(document, "scroll", onMove);
  listen(document, "visibilitychange", () => { if (document.hidden) close(); });
  listen(document, "focusin", onFocusIn);
  listen(document, "focusout", onFocusOut);
  listen(document, "input", onInput);
  listen(document, "keydown", onKeyDown);
  listen(document, "keydown", onEnterKey);
  listen(document, "mousedown", onMouseDown);
  listen(document, "click", onFieldClick);
  listen(document, "click", onClick);
  listen(document, "submit", onSubmit);

  const onDomReady = () => { if (!focusEventSeen) offerFocused(); };
  if (document.readyState === "loading") listen(document, "DOMContentLoaded", onDomReady);
  else queueMicrotask(onDomReady);

  onStop(() => {
    close();
    clearTimeout(settling);
    listeners.abort();
    delete globalThis.__rtPasswordsLoaded;
  });
}
