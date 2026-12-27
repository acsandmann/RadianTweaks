// Runs inside an isolated JS world per allowed frame (hidden from page scripts).
// Provides inline Apple Passwords autofill, strong password generation, and submit-to-save.
(send, onStop) => {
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
  const MAX_SUGGESTION_HEIGHT = 232;
  const LAST_AUTOFILL_TTL_MS = 5 * 60_000;
  const LAST_GENERATED_TTL_MS = 10 * 60_000;
  const UI_FONT = '-apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif';

  const everPassword = new WeakSet();
  let fillAnchor = null;
  let lastAutofill = null;
  let lastGenerated = null;
  let suggestionEl = null;
  let suggestionBox = null;
  let anchorField = null;
  let navItems = [];
  let navIndex = -1;
  let navExplicit = false;
  let fillPending = 0;
  let fillSeq = 0;
  let fillWorked = false;
  let offerSeq = 0;
  let focusEventSeen = false;
  let lastSaveKey = "";
  let lastSaveAt = 0;

  const ask = (payload) =>
    new Promise((resolve) => {
      const id = crypto.randomUUID();
      const onReply = ({ detail }) => {
        removeEventListener(id, onReply);
        resolve(detail || {});
      };
      addEventListener(id, onReply);
      send(JSON.stringify({ ...payload, id }));
    });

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
    if (!el || !el.isConnected) return false;
    if (el.offsetParent === null && getComputedStyle(el).position !== "fixed") return false;
    const r = el.getBoundingClientRect();
    if (r.width < 4 || r.height < 4) return false;
    const s = getComputedStyle(el);
    return s.visibility !== "hidden" && s.display !== "none" && parseFloat(s.opacity) >= 0.1;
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

  const removeSuggestion = () => {
    if (suggestionEl) {
      suggestionEl.remove();
      suggestionEl = null;
    }
    suggestionBox = null;
    anchorField = null;
    navItems = [];
    navIndex = -1;
    navExplicit = false;
  };

  const setActiveNav = (i, scroll = true) => {
    navIndex = i;
    navItems.forEach((it, idx) => {
      const on = idx === i;
      it.el.style.background = on ? "rgba(10,132,255,0.20)" : "transparent";
      if (on) it.el.setAttribute("aria-selected", "true");
      else it.el.removeAttribute("aria-selected");
    });
    if (scroll && i >= 0 && navItems[i]) navItems[i].el.scrollIntoView({ block: "nearest" });
  };

  const registerRow = (row, onActivate) => {
    row.setAttribute("role", "option");
    navItems.push({ el: row, onActivate });
    row.addEventListener("mousedown", (e) => {
      if (!e.isTrusted) return;
      e.preventDefault();
      onActivate();
    });
  };

  const positionBox = () => {
    if (!suggestionEl || !anchorField) return;
    if (!anchorField.isConnected || !isVisible(anchorField)) {
      removeSuggestion();
      return;
    }
    const r = anchorField.getBoundingClientRect();
    suggestionEl.style.setProperty("left", `${window.scrollX + r.left}px`, "important");
    suggestionEl.style.setProperty("min-width", `${Math.max(r.width, 224)}px`, "important");
    const vh = window.innerHeight || document.documentElement.clientHeight;
    const below = Math.max(0, vh - r.bottom - 4);
    const above = Math.max(0, r.top - 4);
    const fullHeight = suggestionBox?.scrollHeight || suggestionEl.scrollHeight || 0;
    const placeAbove = fullHeight > below && above > below;
    const available = placeAbove ? above : below;
    if (suggestionBox) suggestionBox.style.maxHeight = `${Math.min(MAX_SUGGESTION_HEIGHT, available)}px`;
    const h = suggestionEl.getBoundingClientRect().height || suggestionEl.offsetHeight || 0;
    if (placeAbove) suggestionEl.style.setProperty("top", `${window.scrollY + r.top - h - 4}px`, "important");
    else suggestionEl.style.setProperty("top", `${window.scrollY + r.bottom + 4}px`, "important");
  };

  const keyIconSvg = () => {
    const svg = document.createElementNS("http://www.w3.org/2000/svg", "svg");
    svg.setAttribute("viewBox", "0 0 16 16");
    svg.setAttribute("width", "14");
    svg.setAttribute("height", "14");
    svg.style.flexShrink = "0";
    svg.style.opacity = "0.72";
    const path = document.createElementNS("http://www.w3.org/2000/svg", "path");
    path.setAttribute("fill", "currentColor");
    path.setAttribute("d", "M10.5 2a3.5 3.5 0 0 0-3.32 4.6L2.29 11.5a1 1 0 0 0-.29.7V14a.5.5 0 0 0 .5.5H4.5a.5.5 0 0 0 .5-.5v-1h1a.5.5 0 0 0 .5-.5v-1h1l1.9-1.9A3.5 3.5 0 1 0 10.5 2Zm0 2a1.5 1.5 0 1 1 0 3 1.5 1.5 0 0 1 0-3Z");
    svg.appendChild(path);
    return svg;
  };

  const buildSuggestionBox = (field) => {
    removeSuggestion();
    anchorField = field;
    const host = document.createElement("div");
    host.style.setProperty("all", "initial", "important");
    host.style.setProperty("position", "absolute", "important");
    host.style.setProperty("z-index", "2147483647", "important");
    host.style.setProperty("display", "inline-block", "important");
    host.style.setProperty("box-sizing", "border-box", "important");
    const root = host.attachShadow({ mode: "closed" });
    const style = document.createElement("style");
    style.textContent = `.rt-pw-box{scrollbar-width:none;-ms-overflow-style:none}.rt-pw-box::-webkit-scrollbar{display:none}`;
    root.appendChild(style);
    const box = document.createElement("div");
    box.className = "rt-pw-box";
    box.setAttribute("role", "listbox");
    box.setAttribute("aria-label", "Apple Passwords suggestions");
    Object.assign(box.style, {
      display: "inline-block",
      boxSizing: "border-box",
      minWidth: "100%",
      maxHeight: `${MAX_SUGGESTION_HEIGHT}px`,
      overflowX: "hidden",
      overflowY: "auto",
      overscrollBehavior: "contain",
      padding: "4px",
      background: "Canvas",
      color: "CanvasText",
      colorScheme: "light dark",
      border: "1px solid rgba(128,128,128,0.28)",
      borderRadius: "14px",
      backdropFilter: "blur(26px) saturate(185%)",
      webkitBackdropFilter: "blur(26px) saturate(185%)",
      font: `13px/1.35 ${UI_FONT}`,
    });
    box.style.setProperty("background", "light-dark(rgba(252,252,253,0.78), rgba(28,28,30,0.74))");
    box.style.setProperty("border-color", "light-dark(rgba(0,0,0,0.10), rgba(255,255,255,0.14))");
    box.style.setProperty(
      "box-shadow",
      "0 12px 32px rgba(0,0,0,0.22), inset 0 0.5px 0 light-dark(rgba(255,255,255,0.8), rgba(255,255,255,0.12))"
    );
    root.appendChild(box);
    (document.body || document.documentElement).appendChild(host);
    suggestionEl = host;
    suggestionBox = box;
    positionBox();
    return box;
  };

  const makeRow = () => {
    const row = document.createElement("div");
    Object.assign(row.style, {
      display: "flex",
      alignItems: "center",
      gap: "8px",
      padding: "7px 10px",
      borderRadius: "9px",
      cursor: "pointer",
      userSelect: "none",
    });
    return row;
  };

  const appendLoginRows = (box, field, logins) => {
    for (const login of logins) {
      const row = makeRow();
      row.appendChild(keyIconSvg());
      const text = document.createElement("div");
      text.textContent = login.username || "(no username)";
      Object.assign(text.style, { whiteSpace: "nowrap", overflow: "hidden", textOverflow: "ellipsis" });
      row.appendChild(text);
      registerRow(row, () => {
        removeSuggestion();
        // The first of two steps only wants a name, so there's no need for the password or Touch ID yet.
        if (login.username && !isPasswordField(field) && !allInputs(field).some((i) => isPasswordField(i) && isFillable(i))) {
          setValue(field, login.username);
          rememberFill(login.username, "");
          send(JSON.stringify({ type: "picked", username: login.username }));
          return;
        }
        fillAnchor = field;
        waitForFill(field, { type: "inlineFill", username: login.username });
      });
      box.appendChild(row);
    }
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

  // macOS can ask for Touch ID, which takes the focus away for a while. The list stays away until there's an answer.
  const waitForFill = async (field, request) => {
    const token = ++fillSeq;
    fillPending = token;
    fillWorked = false;
    const { error, filled } = await ask(request);
    if (fillPending !== token) return;
    fillPending = 0;
    const problem = error || (filled && !fillWorked ? "Couldn’t find where to fill this in." : "");
    if (problem) showProblem(liveField(field), problem);
  };

  const showProblem = (field, text) => {
    if (!field?.isConnected) return;
    const box = buildSuggestionBox(field);
    const row = makeRow();
    row.textContent = text;
    row.style.cursor = "default";
    row.style.opacity = "0.72";
    box.appendChild(row);
    positionBox();
  };

  // A key, a name, and something about it below.
  const makeNamedRow = (name, about) => {
    const row = makeRow();
    const text = document.createElement("div");
    text.style.minWidth = "0";
    const title = document.createElement("div");
    title.textContent = name;
    title.style.fontWeight = "500";
    text.append(title);
    if (about) {
      const detail = document.createElement("div");
      detail.textContent = about;
      Object.assign(detail.style, { fontSize: "11.5px", opacity: "0.65", whiteSpace: "nowrap", overflow: "hidden", textOverflow: "ellipsis" });
      text.append(detail);
    }
    row.append(keyIconSvg(), text);
    return row;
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

  const buildCodeSuggestion = async (field) => {
    if (field.value) return;
    const isSure = codeField(field) === "sure";
    const seq = ++offerSeq;
    const { locked, codes = [] } = await ask({ type: "codes" });
    if (seq !== offerSeq || field !== deepActiveElement() || fillPending || field.value) return;
    if (locked ? !isSure : !codes.length) {
      if (anchorField === field) removeSuggestion();
      return;
    }
    const box = buildSuggestionBox(field);
    if (locked) appendUnlockRow(box, field);
    codes.forEach(({ name, domain, source }, index) => {
      const row = makeNamedRow("Verification Code", name || domain ? [name, domain].filter(Boolean).join(" — ") : source && `From ${source}`);
      registerRow(row, () => {
        removeSuggestion();
        fillAnchor = field;
        waitForFill(field, { type: "fillCode", index });
      });
      box.appendChild(row);
    });
    setActiveNav(0, false);
    positionBox();
  };

  // In one field, or a digit in each of several.
  const fillCode = (field, code) => {
    if (!field?.isConnected) return false;
    if (field.maxLength === 1) {
      const boxes = allInputs(field).filter((i) => i.maxLength === 1 && i.form === field.form && isVisible(i));
      if (boxes.length < code.length) return false;
      const start = boxes.length === code.length ? 0 : Math.min(boxes.indexOf(field), boxes.length - code.length);
      [...code].forEach((digit, i) => { boxes[start + i].focus(); setValue(boxes[start + i], digit); });
    } else setValue(field, code);
    return true;
  };

  const onFillCodeEvent = ({ detail }) => {
    if (!isSupportedCredentialPage() || !detail?.code || location.hostname.toLowerCase() !== detail.expectedHost) return;
    fillWorked = fillCode(liveField(fillAnchor || deepActiveElement()), detail.code);
  };

  const onLookAgainEvent = () => {
    const field = deepActiveElement();
    if (!(field instanceof HTMLInputElement) || field.value || fillPending || !isSupportedCredentialPage()) return;
    if (codeField(field)) buildCodeSuggestion(field);
    else if (isOfferField(field)) buildOfferSuggestion(field, !isLoginField(field));
  };

  const appendSeparator = (box) => {
    const line = document.createElement("div");
    Object.assign(line.style, { height: "1px", margin: "4px 6px", background: "rgba(128,128,128,0.22)" });
    box.appendChild(line);
  };

  const appendGeneratorOptions = (box, field) => {
    for (const { label, value } of suggestPasswords(field)) {
      const row = makeRow();
      const text = document.createElement("div");
      text.style.minWidth = "0";
      const title = document.createElement("div");
      title.textContent = label;
      title.style.fontWeight = "500";
      const preview = document.createElement("div");
      preview.textContent = value;
      Object.assign(preview.style, {
        font: "11.5px/1.35 ui-monospace, SFMono-Regular, Menlo, monospace",
        opacity: "0.65",
        whiteSpace: "nowrap",
        overflow: "hidden",
        textOverflow: "ellipsis",
      });
      text.append(title, preview);
      row.append(keyIconSvg(), text);
      registerRow(row, () => {
        removeSuggestion();
        fillGeneratedPassword(field, value);
      });
      box.appendChild(row);
    }
  };

  const deepActiveElement = () => {
    let a = document.activeElement;
    while (a?.shadowRoot?.activeElement) a = a.shadowRoot.activeElement;
    return a;
  };

  const appendUnlockRow = (box, field) => {
    const row = makeRow();
    const label = document.createElement("div");
    label.textContent = "Unlock Apple Passwords…";
    label.style.fontWeight = "500";
    row.append(keyIconSvg(), label);
    registerRow(row, () => {
      removeSuggestion();
      fillAnchor = field;
      ask({ type: "unlock" });
    });
    box.appendChild(row);
  };

  const buildOfferSuggestion = async (field, weak = false) => {
    const { role, sure } = isPasswordish(field) ? passwordRole(field) : { role: "" };
    const wantsNew = role === "new" && !field.value;
    const seq = ++offerSeq;
    // A saved password is no use where a new one goes.
    const res = wantsNew && sure ? { ok: true, logins: [] } : await ask({ type: "inlineLogins" });
    if (seq !== offerSeq || field !== deepActiveElement() || fillPending) return;
    const locked = !!res?.locked;
    const logins = !locked && Array.isArray(res?.logins) ? res.logins : [];
    const passkey = !!res?.passkey;
    if (!res?.ok || !((locked && !weak) || logins.length || wantsNew || passkey)) {
      if (anchorField === field) removeSuggestion();
      return;
    }
    const box = buildSuggestionBox(field);
    if (wantsNew) appendGeneratorOptions(box, field);
    if (navItems.length && ((locked && !weak) || logins.length)) appendSeparator(box);
    if (locked && !weak) appendUnlockRow(box, field);
    else if (!locked) appendLoginRows(box, field, logins);
    // Return takes the first row, so it takes a passkey only once someone has moved to it.
    if (navItems.length) setActiveNav(0, false);
    if (passkey) {
      if (navItems.length) appendSeparator(box);
      const row = makeNamedRow("Use a Passkey…");
      registerRow(row, () => {
        removeSuggestion();
        send(JSON.stringify({ type: "passkey" }));
      });
      box.appendChild(row);
    }
    if (!navItems.length) return removeSuggestion();
    positionBox();
  };

  // Out of the way for people who type their own, and back if they clear it.
  const onInput = (e) => {
    const field = (e.composedPath ? e.composedPath()[0] : null) || e.target;
    if (!e.isTrusted || !(field instanceof HTMLInputElement)) return;
    const wantsCode = !!codeField(field);
    if (!wantsCode && !isNewPassword(field)) return;
    if (field.value) {
      offerSeq++;
      if (anchorField === field) removeSuggestion();
    } else if (!suggestionEl) (wantsCode ? buildCodeSuggestion : buildOfferSuggestion)(field);
  };

  // Native -> page events (delivered inside our isolated world).
  const onFillEvent = ({ detail }) => {
    const expectedHost = typeof detail?.expectedHost === "string" ? detail.expectedHost.toLowerCase() : "";
    if (!isSupportedCredentialPage() || !expectedHost || location.hostname.toLowerCase() !== expectedHost) return;
    const filled = fillCredentials(detail.username, detail.password, liveField(fillAnchor || deepActiveElement()));
    fillWorked = filled;
    if (filled) {
      removeSuggestion();
      rememberFill(detail.username, detail.password);
    }
  };

  const onUnlockedEvent = () => {
    const target = liveField(fillAnchor) || deepActiveElement();
    if (codeField(target)) {
      target.focus();
      buildCodeSuggestion(target);
      return;
    }
    if (target instanceof HTMLInputElement && isOfferField(target)) {
      target.focus();
      buildOfferSuggestion(target, !isLoginField(target));
    }
  };

  // Resolve the login <input> associated with a clicked element (handles floating <label> and wrapper <div>s like Instagram).
  const fieldForTarget = (target) => {
    if (target instanceof HTMLInputElement) return target;
    if (!(target instanceof Element)) return null;
    const label = target.closest("label");
    if (label?.control instanceof HTMLInputElement) return label.control;
    if (anchorField && target.contains(anchorField)) return anchorField;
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
    const field = (e.composedPath ? e.composedPath()[0] : null) || e.target;
    if (field instanceof HTMLInputElement && field.type === "password") everPassword.add(field);
    if (fillPending || !(field instanceof HTMLInputElement)) return;
    if (codeField(field)) {
      if (!isSupportedCredentialPage()) return;
      if (anchorField === field && suggestionEl) positionBox();
      else buildCodeSuggestion(field);
      return;
    }
    const strong = isLoginField(field);
    if (!strong && !isIdentifierFallbackField(field)) return;
    if (!isSupportedCredentialPage()) return;
    if (anchorField === field && suggestionEl) {
      positionBox();
      return;
    }
    const v = (field.value || "").trim();
    if (v && lastAutofill && lastAutofill.host === location.hostname && Date.now() - lastAutofill.at < 8000 &&
        (v === (lastAutofill.username || "") || v === (lastAutofill.password || ""))) {
      removeSuggestion();
      return;
    }
    buildOfferSuggestion(field, !strong);
  };

  const onSuggestionKeydown = (e) => {
    if (!e.isTrusted || !suggestionEl) return;
    if (e.key === "Escape") {
      removeSuggestion();
      e.preventDefault();
      e.stopPropagation();
      return;
    }
    const target = (e.composedPath && e.composedPath()[0]) || e.target;
    if (!navItems.length || target !== anchorField) return;
    if (e.key === "ArrowDown") {
      setActiveNav((navIndex + 1) % navItems.length);
      navExplicit = true;
      e.preventDefault();
    } else if (e.key === "ArrowUp") {
      setActiveNav((navIndex - 1 + navItems.length) % navItems.length);
      navExplicit = true;
      e.preventDefault();
    } else if (e.key === "Enter") {
      if (navIndex >= 0 && (navExplicit || !anchorField.value)) {
        // Not even onEnterKey: this isn't sending the form.
        e.preventDefault();
        e.stopImmediatePropagation();
        navItems[navIndex].onActivate();
      } else {
        removeSuggestion();
      }
    }
  };

  const onSuggestionMouseMove = (e) => {
    if (!suggestionEl || !e.isTrusted) return;
    const idx = navItems.findIndex(({ el }) => {
      const r = el.getBoundingClientRect();
      return e.clientX >= r.left && e.clientX <= r.right && e.clientY >= r.top && e.clientY <= r.bottom;
    });
    if (idx >= 0 && idx !== navIndex) {
      setActiveNav(idx, false);
      navExplicit = true;
    }
  };

  const onFocusOut = (e) => {
    if (!suggestionEl || e.target !== anchorField) return;
    if (e.relatedTarget && suggestionEl.contains(e.relatedTarget)) return;
    removeSuggestion();
  };

  const onMouseDown = (e) => {
    const target = (e.composedPath ? e.composedPath()[0] : null) || e.target;
    const field = fieldForTarget(target);
    if (suggestionEl) {
      if (suggestionEl.contains(target) || target === anchorField || (field && field === anchorField)) return;
      if (field && isOfferField(field)) return;
      removeSuggestion();
    }
  };

  const onFieldClick = (e) => {
    if (!e.isTrusted) return;
    const target = (e.composedPath ? e.composedPath()[0] : null) || e.target;
    if (suggestionEl && suggestionEl.contains(target)) return;
    const field = fieldForTarget(target);
    if (field && (codeField(field) || isOfferField(field)) && (!suggestionEl || anchorField !== field)) {
      setTimeout(() => {
        if (deepActiveElement() === field && (!suggestionEl || anchorField !== field)) {
          onFocusIn({ target: field, composedPath: () => [field] });
        }
      }, 0);
    }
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
    removeSuggestion();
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
      removeSuggestion();
      maybeOfferSave(t.form || document);
    }
  };

  const onWindowFocus = () => {
    setTimeout(() => {
      const field = deepActiveElement();
      if (field instanceof HTMLInputElement) onFocusIn({ target: field, composedPath: () => [field] });
    }, 0);
  };

  addEventListener("rtPasswordsFill", onFillEvent);
  addEventListener("rtPasswordsFillCode", onFillCodeEvent);
  addEventListener("rtPasswordsLookAgain", onLookAgainEvent);
  addEventListener("rtPasswordsUnlocked", onUnlockedEvent);
  window.addEventListener("focus", onWindowFocus);
  window.addEventListener("resize", positionBox, true);
  document.addEventListener("focusin", onFocusIn, true);
  document.addEventListener("input", onInput, true);
  document.addEventListener("keydown", onSuggestionKeydown, true);
  document.addEventListener("mousemove", onSuggestionMouseMove, true);
  document.addEventListener("scroll", positionBox, true);
  document.addEventListener("focusout", onFocusOut, true);
  document.addEventListener("mousedown", onMouseDown, true);
  document.addEventListener("click", onFieldClick, true);
  document.addEventListener("submit", onSubmit, true);
  document.addEventListener("click", onClick, true);
  document.addEventListener("keydown", onEnterKey, true);

  const onDomReady = () => {
    if (focusEventSeen) return;
    const field = deepActiveElement();
    if (field instanceof HTMLInputElement) onFocusIn({ target: field, composedPath: () => [field] });
  };

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", onDomReady, { once: true });
  } else {
    queueMicrotask(onDomReady);
  }

  if (typeof onStop === "function") {
    onStop(() => {
      removeSuggestion();
      removeEventListener("rtPasswordsFill", onFillEvent);
      removeEventListener("rtPasswordsFillCode", onFillCodeEvent);
      removeEventListener("rtPasswordsLookAgain", onLookAgainEvent);
      removeEventListener("rtPasswordsUnlocked", onUnlockedEvent);
      window.removeEventListener("focus", onWindowFocus);
      window.removeEventListener("resize", positionBox, true);
      document.removeEventListener("DOMContentLoaded", onDomReady);
      document.removeEventListener("focusin", onFocusIn, true);
      document.removeEventListener("input", onInput, true);
      document.removeEventListener("keydown", onSuggestionKeydown, true);
      document.removeEventListener("mousemove", onSuggestionMouseMove, true);
      document.removeEventListener("scroll", positionBox, true);
      document.removeEventListener("focusout", onFocusOut, true);
      document.removeEventListener("mousedown", onMouseDown, true);
      document.removeEventListener("click", onFieldClick, true);
      document.removeEventListener("submit", onSubmit, true);
      document.removeEventListener("click", onClick, true);
      document.removeEventListener("keydown", onEnterKey, true);
      delete globalThis.__rtPasswordsLoaded;
    });
  }
}
