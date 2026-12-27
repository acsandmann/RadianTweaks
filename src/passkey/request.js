// Runs in the small window, which belongs to the site that asked. main.swift puts the request in place of REQUEST,
// and whether passkeys that the browser keeps for itself are lost. The answer is in window.answer once there is one.
(({ kind, origin, publicKey }, keepsNothing) => {
  const encode = (value) => {
    let text = "";
    const bytes = ArrayBuffer.isView(value) ? new Uint8Array(value.buffer, value.byteOffset, value.byteLength) : new Uint8Array(value);
    for (const byte of bytes) text += String.fromCharCode(byte);
    return btoa(text).replaceAll("+", "-").replaceAll("/", "_").replaceAll("=", "");
  };
  const decode = (text) => Uint8Array.from(atob(text.replaceAll("-", "+").replaceAll("_", "/")), (c) => c.charCodeAt(0)).buffer;
  const map = (value, change) => {
    const changed = change(value);
    if (changed !== undefined) return changed;
    if (Array.isArray(value)) return value.map((each) => map(each, change));
    if (value && typeof value === "object") return Object.fromEntries(Object.entries(value).map(([key, each]) => [key, map(each, change)]));
    return value;
  };
  const unpack = (value) => map(value, (each) => (each?.$bytes === undefined ? undefined : decode(each.$bytes)));
  const pack = (value) => map(value, (each) => (each instanceof ArrayBuffer || ArrayBuffer.isView(each) ? { $bytes: encode(each) } : undefined));

  const read = (credential) => {
    const { id, authenticatorAttachment, response } = credential;
    const found = {};
    for (const name of ["clientDataJSON", "authenticatorData", "signature", "userHandle", "attestationObject"])
      if (response[name]) found[name] = encode(response[name]);
    if (kind === "create") {
      found.transports = response.getTransports();
      found.authenticatorData = encode(response.getAuthenticatorData());
      found.publicKeyAlgorithm = response.getPublicKeyAlgorithm();
      // Someone can still pick the browser itself over Apple Passwords. Its passkey would be gone with its profile,
      // so the site must never hear of it. One that's saved in Apple Passwords says it can be on several devices.
      const isKept = authenticatorAttachment !== "platform" || new Uint8Array(response.getAuthenticatorData())[32] & 8;
      if (keepsNothing && !isKept) throw new DOMException("The passkey has to be saved in Passwords.", "NotAllowedError");
      const key = response.getPublicKey();
      if (key) found.publicKey = encode(key);
    }
    return { id, authenticatorAttachment, response: found, extensions: pack(credential.getClientExtensionResults()) };
  };

  document.title = `${kind === "get" ? "Sign in to" : "Create a passkey for"} ${new URL(origin).host}`;
  const options = unpack(publicKey);
  // Straight to Apple Passwords, unless the site has a wish of its own.
  if (kind === "get" && !options.allowCredentials?.length && !options.hints?.length) options.hints = ["client-device"];
  const controller = new AbortController();
  window.stopAsking = () => controller.abort();
  return navigator.credentials[kind]({ publicKey: options, signal: controller.signal }).then(
    (credential) => ({ credential: read(credential) }),
  ).catch(({ name, message }) => ({ error: { name, message } })).then((answer) => {
    window.answer = answer;
    return JSON.stringify(answer);
  });
})(REQUEST)
