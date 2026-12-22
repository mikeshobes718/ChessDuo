import assert from "node:assert/strict";
import { Chess } from "npm:chess.js@1.4.0";

// Capture the production entry point without listening, reading secrets or
// requesting permissions. Use an ephemeral signing key for the APNs stub.
let serveGame: (request: Request) => Promise<Response>;
async function loadGame() {
  const keys = await crypto.subtle.generateKey(
    { name: "ECDSA", namedCurve: "P-256" },
    true,
    ["sign"],
  );
  const key = await crypto.subtle.exportKey("pkcs8", keys.privateKey);
  const env: Record<string, string> = {
    BERTH_API_URL: "https://rows.invalid",
    BERTH_APP: "test",
    BERTH_SECRET_KEY: "test",
    APNS_KEY: btoa(String.fromCharCode(...new Uint8Array(key))),
    APNS_KEY_ID: "test",
    APNS_TEAM_ID: "test",
    APNS_BUNDLE_ID: "test",
  };
  const { serve } = Deno;
  const { get } = Deno.env;
  try {
    Deno.env.get = (name) => env[name];
    Object.assign(Deno, {
      serve: (handler: typeof serveGame) => {
        serveGame = handler;
      },
    });
    return await import("../functions/game.ts");
  } finally {
    Deno.serve = serve;
    Deno.env.get = get;
  }
}

const { playFromHistory, fenAfterUndo, formatAlert } = await loadGame();
const cycle = ["Nf3", "Nf6", "Ng1", "Ng8"];

function sequence(sans: string[]) {
  const chess = new Chess();
  const history = sans.map((san) => chess.move(san));
  return { fen: chess.fen(), history };
}

function play(sans: string[], from: string, to: string) {
  const { fen, history } = sequence(sans);
  return playFromHistory(fen, history, { from, to, promotion: "q" });
}

Deno.test("the initial position counts once and only its fifth occurrence ends play", () => {
  for (let cycles = 1; cycles <= 4; cycles++) {
    const sans = Array(cycles).fill(cycle).flat();
    const result = play(sans.slice(0, -1), "f6", "g8");
    assert.equal(result.endReason, cycles === 4 ? "repetition" : null);
  }
});

Deno.test("Swift distinguishes a double push even without a legal en passant capture", () => {
  const sans = ["e4", "e5", ...Array(4).fill(cycle).flat()];
  assert.equal(play(sans.slice(0, -1), "f6", "g8").endReason, null);
  assert.equal(play(sans, "g1", "f3").endReason, "repetition");
});

Deno.test("accepted undo retains a knight, rook or bishop promotion from SAN", () => {
  for (const piece of ["N", "R", "B"]) {
    const sans = ["a4", "h5", "a5", "h4", "a6", "h3", "axb7", "hxg2", `bxa8=${piece}`, "d6"];
    const { fen, history } = sequence(sans);
    const undone = fenAfterUndo(fen, history);
    assert.equal(undone, history.at(-1)?.before);
    assert.equal(undone[0], piece);
  }
});

Deno.test("invalid, missing or mismatched SAN falls back to the saved position", () => {
  const { fen, history } = sequence(["e4", "e5"]);
  for (const entries of [[], [{ san: "?" }], [{ san: "d4" }]]) {
    const result = playFromHistory(fen, entries, { from: "g1", to: "f3", promotion: "q" });
    assert.equal(result.chess.fen(), sequence(["e4", "e5", "Nf3"]).fen);
  }
  const legacy = history.map(({ from, to }) => ({ from, to, san: "" }));
  assert.equal(fenAfterUndo(fen, legacy), history[0].after);
  const nearDraw = sequence(Array(4).fill(cycle).flat().slice(0, -1));
  const wrongClock = nearDraw.fen.replace(" 15 8", " 14 8");
  assert.notEqual(wrongClock, nearDraw.fen);
  assert.equal(
    playFromHistory(wrongClock, nearDraw.history, { from: "f6", to: "g8", promotion: "q" }).endReason,
    null,
  );
});

Deno.test("move finishes distinguish checkmate, stalemate, material and fifty moves", () => {
  assert.equal(play(["f3", "e5", "g4"], "d8", "h4").endReason, "checkmate");
  for (
    const [fen, from, to, reason] of [
      ["7k/5K2/4Q3/8/8/8/8/8 w - - 0 1", "e6", "g6", "stalemate"],
      ["7k/8/8/8/8/8/4b3/4K3 w - - 0 1", "e1", "e2", "material"],
      ["7k/8/8/8/8/8/4R3/4K3 w - - 99 51", "e2", "e3", "fifty_moves"],
    ]
  ) {
    assert.equal(playFromHistory(fen, [], { from, to, promotion: "q" }).endReason, reason);
  }
});

Deno.test("missing or failed translations fall back safely", () => {
  for (const language of [null, undefined, "fr"]) {
    assert.equal(formatAlert((lang) => lang, language)?.body, "en");
  }
  assert.equal(
    formatAlert((lang) => {
      if (lang !== "en") throw new Error("missing translation");
      return "English";
    }, "pt-BR")?.body,
    "English",
  );
  assert.equal(
    formatAlert(() => {
      throw new Error("bad formatter");
    }, "es"),
    null,
  );
});

// Minimal in-memory Berth rows and APNs. Exercise actual 2.2 request shapes
// and response projections without opening a socket or using live credentials.
type Row = Record<string, unknown>;
type Push = {
  kind: string;
  aps: { alert: { title: string; body: string }; category?: string };
  nudgeId?: string;
};

async function withRoom(
  test: (room: {
    game: Row;
    archives: Row[];
    devices: Row[];
    pushes: Push[];
    call: (action: string, color: "white" | "black", extra?: Row) => Promise<Row>;
    faults: { archiveConflict?: boolean; apns?: boolean };
    archiveWrites: number;
  }) => Promise<void>,
) {
  const game: Row = { id: "room", version: 1 };
  const archives: Row[] = [];
  const devices: Row[] = [];
  const pushes: Push[] = [];
  const faults = { archiveConflict: false, apns: false };
  let archiveWrites = 0;
  const original = globalThis.fetch;
  globalThis.fetch = async (input, init) => {
    const url = new URL(String(input));
    const body = init?.body ? JSON.parse(String(init.body)) : {};
    if (url.hostname === "api.push.apple.com") {
      pushes.push(body);
      if (faults.apns) throw new Error("simulated delivery failure");
      return new Response(null);
    }
    const query = url.searchParams;
    const table = url.pathname.split("/").at(-2);
    const rows = table === "games" ? [game] : table === "match_archives" ? archives : devices;
    if (init?.method === "POST") {
      if (table === "games") Object.assign(game, body);
      if (table === "push_tokens") devices.push(body);
      if (table === "match_archives") {
        archiveWrites++;
        archives.push({ id: String(archiveWrites), ...body });
        // Another writer inserted this same row between the lookup and POST.
        if (faults.archiveConflict) return new Response("simulated duplicate", { status: 409 });
      }
      return Response.json({ rows });
    }
    const filtered = rows.filter((row) =>
      [...query].every(([key, value]) => !value.startsWith("eq.") || value === "eq." + row[key])
    );
    if (init?.method === "PATCH") {
      for (const row of filtered) Object.assign(row, body);
    }
    const columns = query.get("select")?.split(",");
    return Response.json({
      rows: columns
        ? filtered.map((row) => Object.fromEntries(columns.map((key) => [key, row[key]])))
        : filtered,
    });
  };

  try {
    const tokens: Partial<Record<"white" | "black", unknown>> = {};
    async function call(action: string, color: "white" | "black", extra: Row = {}) {
      const response = await serveGame(
        new Request("https://game.invalid", {
          method: "POST",
          body: JSON.stringify({
            action,
            roomCode: game.room_code,
            version: game.version,
            clientVersion: "2.2",
            playerToken: tokens[color],
            ...extra,
          }),
        }),
      );
      assert.equal(response.status, 200, action);
      return await response.json() as Row;
    }
    const creator = await call("create", "white", { name: "Alex" });
    tokens.white = creator.playerToken;
    const joiner = await call("join", "black", { name: "Sam" });
    tokens.black = joiner.playerToken;
    assert.equal(creator.round, 1);
    assert.equal(joiner.playerColor, "black");
    assert.equal(joiner.endReason, null);
    await test({
      game,
      archives,
      devices,
      pushes,
      call,
      faults,
      get archiveWrites() {
        return archiveWrites;
      },
    });
  } finally {
    globalThis.fetch = original;
  }
}

Deno.test("per-device turns, nudges and mate survive failed APNs delivery", () =>
  withRoom(async ({ game, call, devices, pushes, faults }) => {
    for (const [i, language] of ["pt-BR", "es-MX", null].entries()) {
      await call("registerPush", "white", {
        apnsToken: String(i).repeat(64),
        language,
        turnAlerts: i !== 1,
      });
    }
    assert.deepEqual(devices.map((row) => row.language), ["pt", "es", null]);
    await call("nudge", "black", { language: "es" });
    assert.deepEqual(pushes.map((p) => p.aps.alert.title), [
      "Alex, sua vez",
      "Alex, te toca",
      "Alex, your move",
    ]);
    assert(pushes.every((p) => p.aps.category === "NUDGE" && p.nudgeId));
    pushes.length = 0;
    const move = (color: "white" | "black", from: string, to: string) =>
      call("move", color, { move: { from, to }, assisted: true, language: "es" });
    await move("white", "f2", "f3");
    await move("black", "e7", "e5");
    assert.deepEqual(pushes.map((p) => p.aps.alert.title), ["Sua vez", "Your move"]);
    pushes.length = 0;
    await move("white", "g2", "g4");
    faults.apns = true;
    const finish = await move("black", "d8", "h4");
    assert.equal(finish.status, "black_won");
    assert.equal(finish.endReason, "checkmate");
    assert.equal(game.end_reason, "checkmate");
    assert.equal(finish.result, "Ganaron las Negras");
    assert(pushes.every((p) => p.kind === "gameover"));
    assert.equal(pushes.length, 3);
    assert.match(pushes[0].aps.alert.body, /^Pretas venceram na sala/);
    assert.match(pushes[1].aps.alert.body, /^Ganaron las Negras en la sala/);
    assert.match(pushes[2].aps.alert.body, /^Black won in room/);
  }));

Deno.test("rematch archives each round once and resets both players' nudge state", () =>
  withRoom(async (room) => {
    const { game, call, archives, faults } = room;
    const now = new Date().toISOString();
    Object.assign(game, {
      white_nudge_count: 8,
      black_nudge_count: 7,
      white_last_nudge_at: now,
      black_last_nudge_at: now,
      last_nudge: { id: "old", fromColor: "black", createdAt: now },
    });
    const ended = await call("resign", "black");
    assert.equal(ended.status, "white_won");
    assert.equal(ended.endReason, "resignation");
    assert.equal(ended.round, 1);
    assert.equal(archives[0].move_count, 0);
    const next = await call("rematch", "white");
    assert.equal(room.archiveWrites, 1);
    assert.equal(next.round, 2);
    assert.equal(next.endReason, null);
    assert.equal(next.result, null);
    assert.equal(next.nudge, null);
    assert.equal(game.last_nudge, null);
    for (const color of ["white", "black"] as const) {
      assert.equal(game[color + "_nudge_count"], 0);
      assert.equal(game[color + "_last_nudge_at"], null);
      const state = await call("state", color);
      assert.equal(state.nudgeRemaining, 8);
      assert.equal(state.nudgeCooldownRemaining, 0);
    }
    await call("offerDraw", "white");
    faults.archiveConflict = true;
    const draw = await call("respondDraw", "black", { accept: true });
    assert.equal(draw.endReason, "agreement");
    assert.equal(draw.round, 2);
    const spectator = await call("spectate", "white");
    assert.equal(spectator.round, 2);
    assert.equal(spectator.endReason, "agreement");
    assert.equal((await call("rematch", "black")).round, 3);
    assert.equal(room.archiveWrites, 2);
    assert.deepEqual(archives.map((row) => row.round), [1, 2]);
    delete archives[0].round; // pre-migration entry
    const list = (await call("listArchives", "white")).archives as Row[];
    assert.equal(list.length, 2);
    assert.equal(list.find((row) => row.id === "1")?.round, null);
    assert.equal(list.find((row) => row.id === "2")?.round, 2);
    assert.equal((await call("getArchive", "black", { archiveId: "2" })).round, 2);
  }));

Deno.test("a 2.2 game with incomplete history can still finish from the stored FEN", () =>
  withRoom(async ({ game, call, archives }) => {
    const { fen } = sequence(["f3", "e5", "g4"]);
    Object.assign(game, {
      fen,
      move_count: 3,
      move_history: [{ from: "g2", to: "g4", san: "g4", by: "white", precision: 75 }],
    });
    const finish = await call("move", "black", {
      move: { from: "d8", to: "h4" },
      language: "pt-BR",
    });
    assert.equal(finish.round, 1);
    assert.equal(finish.moveCount, 4);
    assert.equal(finish.gameOver, true);
    assert.equal(finish.result, "Pretas venceram");
    assert.equal(finish.endReason, "checkmate");
    assert.equal(archives[0].round, 1);
    assert.equal(archives[0].status, "black_won");
  }));
