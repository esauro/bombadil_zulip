#!/usr/bin/env python3
"""A DevTools-protocol shim that makes Zulip desktop's organisation view look
like an ordinary browser tab.

Why this exists
---------------
Zulip desktop is an Electron shell: one BrowserWindow that renders the
organisation sidebar, with each organisation's web app loaded in a `<webview>`
tag inside it (zulip-desktop, app/renderer/js/components/webview.ts). Over the
DevTools protocol that gives two targets:

    type "page"     file://.../app/renderer/main.html   the shell
    type "webview"  https://zulip.test/                 the Zulip web app

`bombadil browser test-external` attaches to the first target of type "page"
and has no option to choose another (find_page in
lib/bombadil-browser/src/browser.rs), so on its own it would test the sidebar
and never see Zulip.

This shim sits between Bombadil and Electron's debugging port and swaps the
labels: "webview" targets are presented as "page", and the shell's "page"
target as "other". It also translates the target *filters* Bombadil sends,
since those are evaluated by the browser against the real types.

One command is rewritten as well. `Page.reload` sent to a webview's session
does not reload the webview: Electron 45 (Chromium 156) reloads the *shell*
window, which tears the webview down and creates a new one under a new target
id -- and Bombadil ends the run when its target is destroyed. Everything else
that navigates behaves (Page.navigate, Page.getNavigationHistory,
Page.navigateToHistoryEntry and a script calling location.reload() all act on
the webview and leave the shell alone), so `Page.reload` is turned into a
`Runtime.evaluate` of `location.reload()`, and the reply is turned back into
the empty result `Page.reload` gives.

Every other message is relayed byte for byte.

Separately from the relay, the shim keeps a protocol connection of its own to
each webview with `Page.setInterceptFileChooserDialog` switched on. Clicking
"attach a file" would otherwise open a native GTK file dialog on the display,
which nothing in the test can operate or close: Bombadil's input goes to the
page, not to the window system. With interception on, the browser hands the
request to the protocol instead of opening the dialog, as headless Chromium
effectively does. The setting lasts only as long as the connection that made
it, which is why the shim holds it open.

It serves the two things Bombadil uses on the debugging port:

    GET /json/version              to learn the browser websocket URL
    WS  /devtools/browser/<id>     the protocol connection itself

Requires python3-websockets (the Debian bookworm package, 10.4).
"""

import asyncio
import http
import json
import os
import sys
import urllib.request

import websockets

LISTEN_HOST = os.environ.get("CDP_PROXY_HOST", "127.0.0.1")
LISTEN_PORT = int(os.environ.get("CDP_PROXY_PORT", "9223"))
UPSTREAM_HOST = os.environ.get("CDP_UPSTREAM_HOST", "127.0.0.1")
UPSTREAM_PORT = int(os.environ.get("CDP_UPSTREAM_PORT", "9222"))

# Real type -> type shown to Bombadil. Anything not listed passes unchanged.
PRESENT_AS = {"webview": "page", "page": "other"}
# Type Bombadil asks for -> real type to ask the browser for.
REQUEST_AS = {"page": "webview"}


def log(message):
    print(f"[cdp-proxy] {message}", file=sys.stderr, flush=True)


def relabel_target_infos(node):
    """Rewrites `type` inside every targetInfo / targetInfos value, in place."""
    if isinstance(node, dict):
        for key, value in node.items():
            if key == "targetInfo" and isinstance(value, dict):
                relabel_one(value)
            elif key == "targetInfos" and isinstance(value, list):
                for info in value:
                    if isinstance(info, dict):
                        relabel_one(info)
            else:
                relabel_target_infos(value)
    elif isinstance(node, list):
        for value in node:
            relabel_target_infos(value)


def relabel_one(info):
    real = info.get("type")
    if real in PRESENT_AS:
        info["type"] = PRESENT_AS[real]


class Relay:
    """The rewriting done on one Bombadil connection."""

    def __init__(self):
        # Ids of Page.reload commands sent on as Runtime.evaluate, whose
        # replies still have to be turned back into a Page.reload reply.
        self.reloads = set()

    def from_browser(self, message):
        """A message from Electron, on its way to Bombadil."""
        if not isinstance(message, str):
            return message
        if self.reloads and message.startswith('{"id":'):
            reply = self.reload_reply(message)
            if reply is not None:
                return reply
        # Screenshots and script sources are large and frequent; only
        # messages that can carry a target description are worth parsing.
        if '"targetInfo' not in message:
            return message
        try:
            data = json.loads(message)
        except ValueError:
            return message
        relabel_target_infos(data)
        return json.dumps(data, separators=(",", ":"))

    def reload_reply(self, message):
        # Chromium writes the id first, so the prefix settles it without
        # parsing every reply while a reload is outstanding.
        for ident in self.reloads:
            if message.startswith(f'{{"id":{ident},'):
                break
        else:
            return None
        self.reloads.discard(ident)
        try:
            data = json.loads(message)
        except ValueError:
            return None
        if "result" in data:
            data["result"] = {}
        return json.dumps(data, separators=(",", ":"))

    def to_browser(self, message):
        """A message from Bombadil, on its way to Electron."""
        if not isinstance(message, str):
            return message
        if '"Page.reload"' in message:
            return self.reload_request(message)
        if '"filter"' not in message:
            return message
        try:
            data = json.loads(message)
        except ValueError:
            return message
        if not str(data.get("method", "")).startswith("Target."):
            return message
        entries = (data.get("params") or {}).get("filter")
        if not isinstance(entries, list):
            return message
        for entry in entries:
            if isinstance(entry, dict) and entry.get("type") in REQUEST_AS:
                entry["type"] = REQUEST_AS[entry["type"]]
        return json.dumps(data, separators=(",", ":"))

    def reload_request(self, message):
        try:
            data = json.loads(message)
        except ValueError:
            return message
        if data.get("method") != "Page.reload" or "id" not in data:
            return message
        self.reloads.add(data["id"])
        data["method"] = "Runtime.evaluate"
        data["params"] = {"expression": "location.reload()"}
        log("Page.reload sent on as location.reload()")
        return json.dumps(data, separators=(",", ":"))


async def pump(source, sink, rewrite):
    try:
        async for message in source:
            await sink.send(rewrite(message))
    except websockets.ConnectionClosed:
        # Either end going away is how a run finishes.
        pass


async def handle(client, path=None):
    path = path or client.path
    upstream_url = f"ws://{UPSTREAM_HOST}:{UPSTREAM_PORT}{path}"
    log(f"client connected, relaying to {upstream_url}")
    try:
        async with websockets.connect(
            upstream_url, max_size=None, ping_interval=None, compression=None
        ) as upstream:
            relay = Relay()
            tasks = [
                asyncio.ensure_future(pump(client, upstream, relay.to_browser)),
                asyncio.ensure_future(pump(upstream, client, relay.from_browser)),
            ]
            _, pending = await asyncio.wait(
                tasks, return_when=asyncio.FIRST_COMPLETED
            )
            for task in pending:
                task.cancel()
    except Exception as error:  # noqa: BLE001 - report and drop the connection
        log(f"relay ended: {error!r}")
    else:
        log("relay ended")


async def hold_file_chooser_interception(target_id, url):
    """Keeps native file dialogs from opening for one webview, until it goes away."""
    try:
        async with websockets.connect(
            url, max_size=None, ping_interval=None, compression=None
        ) as connection:
            # Page.enable first: without it the browser accepts the setting
            # and then opens the native dialog anyway (Electron 45).
            await connection.send(json.dumps({"id": 1, "method": "Page.enable"}))
            # cancel: the page is told at once that nothing was chosen,
            # instead of being left with a file chooser that never returns.
            await connection.send(json.dumps({
                "id": 2,
                "method": "Page.setInterceptFileChooserDialog",
                "params": {"enabled": True, "cancel": True},
            }))
            async for message in connection:
                if not isinstance(message, str):
                    continue
                if message.startswith('{"id":2,'):
                    if '"error"' in message:
                        log(f"file dialog interception refused for {target_id}: {message}")
                    else:
                        log(f"native file dialogs suppressed for webview {target_id}")
                elif '"Page.fileChooserOpened"' in message:
                    log("file chooser requested by the page; no dialog opened")
    except Exception as error:  # noqa: BLE001 - the watcher below reconnects
        log(f"file dialog interception for {target_id} ended: {error!r}")


async def suppress_file_dialogs():
    """Holds interception on every webview, including ones created later."""
    held = {}
    loop = asyncio.get_running_loop()

    def list_targets():
        with urllib.request.urlopen(
            f"http://{UPSTREAM_HOST}:{UPSTREAM_PORT}/json/list", timeout=5
        ) as response:
            return json.load(response)

    while True:
        try:
            targets = await loop.run_in_executor(None, list_targets)
        except Exception:  # noqa: BLE001 - the app may be starting or stopping
            targets = []
        for target in targets:
            ident = target.get("id")
            url = target.get("webSocketDebuggerUrl")
            if target.get("type") != "webview" or not ident or not url:
                continue
            task = held.get(ident)
            if task is None or task.done():
                held[ident] = asyncio.ensure_future(
                    hold_file_chooser_interception(ident, url)
                )
        await asyncio.sleep(2)


async def process_request(path, headers):
    """Answers plain HTTP requests; returns None to let a websocket upgrade proceed."""
    if headers.get("Upgrade", "").lower() == "websocket":
        return None
    try:
        with urllib.request.urlopen(
            f"http://{UPSTREAM_HOST}:{UPSTREAM_PORT}{path}", timeout=5
        ) as response:
            body = response.read()
    except Exception as error:  # noqa: BLE001
        return (
            http.HTTPStatus.BAD_GATEWAY,
            [("Content-Type", "text/plain")],
            f"cdp-proxy: upstream {path} failed: {error!r}\n".encode(),
        )
    # Point websocket URLs back at this shim, or Bombadil would bypass it.
    body = body.replace(
        f"{UPSTREAM_HOST}:{UPSTREAM_PORT}".encode(),
        f"{LISTEN_HOST}:{LISTEN_PORT}".encode(),
    )
    return (
        http.HTTPStatus.OK,
        [("Content-Type", "application/json; charset=UTF-8")],
        body,
    )


async def main():
    async with websockets.serve(
        handle,
        LISTEN_HOST,
        LISTEN_PORT,
        process_request=process_request,
        max_size=None,
        ping_interval=None,
        compression=None,
    ):
        log(
            f"listening on {LISTEN_HOST}:{LISTEN_PORT}, "
            f"upstream {UPSTREAM_HOST}:{UPSTREAM_PORT}"
        )
        await suppress_file_dialogs()


if __name__ == "__main__":
    asyncio.run(main())
