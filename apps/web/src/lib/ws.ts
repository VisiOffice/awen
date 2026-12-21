import type { WsServerFrame } from "./types";

export type WsStatus = "connecting" | "connected" | "disconnected";

export interface AwenSocketHandlers {
  onStatus: (status: WsStatus) => void;
  onFrame: (frame: WsServerFrame) => void;
}

export class AwenSocket {
  private readonly serverUrl: string;
  private readonly token: string;
  private readonly workspaceId: string;
  private readonly handlers: AwenSocketHandlers;
  private ws: WebSocket | null = null;
  private closed = false;
  private retryMs = 500;
  private retryTimer: number | null = null;
  private pingTimer: number | null = null;
  private subscribed = new Set<string>();
  // Last reported presence. Sent again on reconnect, since the server treats a new
  // connection as active.
  private away = false;

  constructor(serverUrl: string, token: string, handlers: AwenSocketHandlers, workspaceId = "") {
    this.serverUrl = serverUrl;
    this.token = token;
    this.workspaceId = workspaceId;
    this.handlers = handlers;
  }

  connect() {
    if (this.closed) return;
    this.handlers.onStatus("connecting");

    const wsUrl = this.buildWsUrl();
    const ws = new WebSocket(wsUrl);
    this.ws = ws;

    ws.onopen = () => {
      this.retryMs = 500;
      this.handlers.onStatus("connected");
      if (this.subscribed.size > 0) {
        this.sendRaw({ op: "subscribe", channel_ids: Array.from(this.subscribed) });
      }
      if (this.away) {
        this.sendRaw({ op: "presence", state: "away" });
      }
      this.pingTimer = window.setInterval(() => {
        this.sendRaw({ op: "ping", ts: Math.floor(Date.now() / 1000) });
      }, 25000);
    };

    ws.onmessage = (ev) => {
      try {
        const frame = JSON.parse(String(ev.data)) as WsServerFrame;
        this.handlers.onFrame(frame);
      } catch {
        // Ignore malformed frame
      }
    };

    ws.onclose = () => {
      if (this.pingTimer !== null) {
        window.clearInterval(this.pingTimer);
        this.pingTimer = null;
      }
      this.ws = null;
      this.handlers.onStatus("disconnected");
      if (!this.closed) {
        this.retryTimer = window.setTimeout(() => this.connect(), this.retryMs);
        this.retryMs = Math.min(this.retryMs * 2, 10000);
      }
    };

    ws.onerror = () => {
      ws.close();
    };
  }

  subscribe(channelIds: string[]) {
    for (const id of channelIds) this.subscribed.add(id);
    this.sendRaw({ op: "subscribe", channel_ids: channelIds });
  }

  /** Away after a stretch without input; active again on the next input. Sends only on a change. */
  setAway(away: boolean) {
    if (this.away === away) return;
    this.away = away;
    this.sendRaw({ op: "presence", state: away ? "away" : "active" });
  }

  sendTyping(channelId: string, threadRootId?: string, label?: string) {
    const payload: Record<string, string> = { op: "typing", channel_id: channelId };
    if (threadRootId) payload.thread_root_id = threadRootId;
    if (label) payload.label = label;
    this.sendRaw(payload);
  }

  close() {
    this.closed = true;
    if (this.retryTimer !== null) window.clearTimeout(this.retryTimer);
    if (this.pingTimer !== null) window.clearInterval(this.pingTimer);
    this.ws?.close();
    this.ws = null;
  }

  private sendRaw(payload: unknown) {
    if (this.ws && this.ws.readyState === WebSocket.OPEN) {
      this.ws.send(JSON.stringify(payload));
    }
  }

  private buildWsUrl(): string {
    const params = new URLSearchParams();
    if (this.token) params.set("token", this.token);
    if (this.workspaceId) params.set("workspace_id", this.workspaceId);
    const qs = params.toString() ? `?${params.toString()}` : "";
    if (this.serverUrl) {
      const clean = this.serverUrl.replace(/\/+$/, "");
      const wsBase = clean.replace(/^http:\/\//i, "ws://").replace(/^https:\/\//i, "wss://");
      return `${wsBase}/v1/ws${qs}`;
    }
    const proto = window.location.protocol === "https:" ? "wss:" : "ws:";
    return `${proto}//${window.location.host}/v1/ws${qs}`;
  }
}
