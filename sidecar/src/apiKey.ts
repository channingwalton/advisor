/// An API key in a request, and in the errors that can come back
/// (issue #177). A server can quote the key in its error, and an error goes to
/// the log, a card and Preferences.

/// The key as a header can hold it. The error of `fetch` quotes a key that no
/// header can hold, so this refuses it first.
export function headerKey(key: string): string {
  if (/^[\x21-\x7e]+$/.test(key)) return key;
  throw new Error("the API key has a space, a line break or another character that a key cannot have (Preferences, Agent)");
}

/// `text` without the key, also as JSON or a URL would write it. Call this
/// before a cut: a part of the key would not match.
export function withoutKey(text: string, key: string | undefined): string {
  if (!key) return text;
  const inJson = JSON.stringify(key).slice(1, -1);
  const forms = new Set([key, inJson, inJson.replaceAll("/", "\\/"), encodeURIComponent(key)]);
  // The longest form first, so that a shorter one leaves no rest of it.
  return [...forms].sort((a, b) => b.length - a.length).reduce((t, form) => t.replaceAll(form, "[API key]"), text);
}

/// The JSON value of a server's line. The error of `JSON.parse` quotes the
/// text, so this gives a fixed one.
export function serverJson(text: string): unknown {
  try {
    return JSON.parse(text);
  } catch {
    throw new Error("the server sent text that is not valid JSON");
  }
}
