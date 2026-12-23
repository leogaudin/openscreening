/** A request that can't be served, with a word that says why. */
export class Trouble extends Error {
  constructor(status, code) { super(code); this.status = status; }

  static answer(error) {
    if (!(error instanceof Trouble)) console.error(error.stack);
    const { status = 500, message = "relay" } = error instanceof Trouble ? error : {};
    return Response.json({ error: message }, { status });
  }
}
