// Runs in every page, before the page's own scripts. Passkey requests go to Passkeys.m as text, and its
// answer comes back as an event only this script knows the name of.
(send) => {
  if (!window.isSecureContext || !window.PublicKeyCredential) return;
  const { get, create } = CredentialsContainer.prototype;

  const bytes = (value) =>
    ArrayBuffer.isView(value) ? new Uint8Array(value.buffer, value.byteOffset, value.byteLength)
    : Object.prototype.toString.call(value) === "[object ArrayBuffer]" ? new Uint8Array(value)
    : null;
  const encode = (value) => {
    let text = "";
    for (const byte of bytes(value)) text += String.fromCharCode(byte);
    return btoa(text).replaceAll("+", "-").replaceAll("/", "_").replaceAll("=", "");
  };
  const decode = (text) =>
    text == null ? null : Uint8Array.from(atob(text.replaceAll("-", "+").replaceAll("_", "/")), (c) => c.charCodeAt(0)).buffer;

  // Data inside a request or answer travels as { $bytes: "…" }.
  const map = (value, change) => {
    const changed = change(value);
    if (changed !== undefined) return changed;
    if (Array.isArray(value)) return value.map((each) => map(each, change));
    if (value && typeof value === "object") return Object.fromEntries(Object.entries(value).map(([key, each]) => [key, map(each, change)]));
    return value;
  };
  const pack = (value) => map(value, (each) => (bytes(each) ? { $bytes: encode(each) } : undefined));
  const unpack = (value) => map(value, (each) => (each?.$bytes === undefined ? undefined : decode(each.$bytes)));

  // An object that passes for one the browser made. Sites can change it: GitHub gives it a toJSON of its own.
  const make = (type, values) => {
    const object = Object.create(type.prototype);
    for (const [name, value] of Object.entries(values)) Object.defineProperty(object, name, { value, enumerable: true, writable: true, configurable: true });
    return object;
  };
  const credential = (kind, { id, authenticatorAttachment, extensions, response }) => {
    const data = Object.fromEntries(["clientDataJSON", "authenticatorData", "signature", "userHandle", "attestationObject", "publicKey"]
      .map((name) => [name, decode(response[name])]));
    const { clientDataJSON, authenticatorData, signature, userHandle, attestationObject, publicKey } = data;
    const toJSON = () => ({ id, rawId: id, type: "public-key", authenticatorAttachment, response: { ...response },
      clientExtensionResults: map(extensions, (each) => each?.$bytes) });
    return make(PublicKeyCredential, {
      id, rawId: decode(id), type: "public-key", authenticatorAttachment, toJSON,
      getClientExtensionResults: () => unpack(extensions),
      response: kind === "get"
        ? make(AuthenticatorAssertionResponse, { clientDataJSON, authenticatorData, signature, userHandle })
        : make(AuthenticatorAttestationResponse, {
            clientDataJSON, attestationObject,
            getAuthenticatorData: () => authenticatorData,
            getPublicKey: () => publicKey,
            getPublicKeyAlgorithm: () => response.publicKeyAlgorithm,
            getTransports: () => [...response.transports],
          }),
    });
  };

  const ask = (kind, original, container, options) => {
    const { signal, publicKey } = options;
    if (signal?.aborted) return Promise.reject(signal.reason);
    const id = crypto.randomUUID();
    const request = JSON.stringify({ id, kind, publicKey: pack(publicKey) });
    return new Promise((resolve, reject) => {
      const start = () => send(request);
      const cancel = () => { send(JSON.stringify({ id, kind: "cancel" })); finish(); reject(signal?.reason ?? new DOMException("The page was closed.", "AbortError")); };
      const answer = ({ detail }) => {
        finish();
        if (detail.credential) resolve(credential(kind, detail.credential));
        else if (detail.error) reject(new DOMException(detail.error.message, detail.error.name));
        else resolve(original.call(container, options));
      };
      const finish = () => {
        removeEventListener(id, answer);
        removeEventListener("focus", start);
        removeEventListener("pagehide", cancel);
        signal?.removeEventListener("abort", cancel);
      };
      addEventListener(id, answer);
      addEventListener("pagehide", cancel);
      signal?.addEventListener("abort", cancel);
      // A page in the background waits until someone looks at it. A new one has no focus for a moment either.
      if (document.hasFocus()) start();
      else addEventListener("focus", start, { once: true });
    });
  };

  // Some requests wait for someone to pick a passkey in a login field. Radian's list of passwords can suggest that.
  const canSuggest = () => new Promise((resolve) => {
    const id = crypto.randomUUID();
    addEventListener(id, ({ detail }) => resolve(!!detail.yes), { once: true });
    send(JSON.stringify({ id, kind: "canSuggest" }));
  });
  const picked = (signal) => new Promise((resolve, reject) => {
    const id = crypto.randomUUID();
    const suggest = () => send(JSON.stringify({ id, kind: "suggest" }));
    const finish = () => {
      send(JSON.stringify({ id, kind: "forget" }));
      removeEventListener(id, pick);
      removeEventListener("pageshow", back);
      signal?.removeEventListener("abort", stop);
    };
    const pick = () => { finish(); resolve(); };
    const stop = () => { finish(); reject(signal.reason); };
    const back = ({ persisted }) => { if (persisted) suggest(); };
    if (signal?.aborted) return reject(signal.reason);
    addEventListener(id, pick);
    addEventListener("pageshow", back);
    signal?.addEventListener("abort", stop);
    suggest();
  });
  const suggest = async (original, container, options) => {
    if (!(await canSuggest())) return original.call(container, options);
    for (;;) {
      await picked(options.signal);
      // The site doesn't hear of it when someone changes their mind. They can pick it again.
      try { return await ask("get", original, container, options); } catch (error) { if (error?.name !== "NotAllowedError") throw error; }
    }
  };

  const wrap = (kind, original) => ({
    [kind](options) {
      if (options?.publicKey && options.mediation === "conditional" && kind === "get") return suggest(original, this, options);
      if (!options?.publicKey || options.mediation === "conditional") return original.apply(this, arguments);
      return ask(kind, original, this, options);
    },
  })[kind];
  CredentialsContainer.prototype.get = wrap("get", get);
  CredentialsContainer.prototype.create = wrap("create", create);
  // Without suggestions, sites show a passkey button.
  const { getClientCapabilities } = PublicKeyCredential;
  if (getClientCapabilities)
    PublicKeyCredential.getClientCapabilities = async function () {
      return { ...(await getClientCapabilities.call(this)), conditionalGet: await canSuggest(), passkeyPlatformAuthenticator: true, userVerifyingPlatformAuthenticator: true };
    };
  PublicKeyCredential.isConditionalMediationAvailable = async function () { return canSuggest(); };
  PublicKeyCredential.isUserVerifyingPlatformAuthenticatorAvailable = async function () { return true; };
}
