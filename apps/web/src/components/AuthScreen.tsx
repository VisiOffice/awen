import { useState, type FormEvent } from "react";
import { AwenApi } from "../lib/api";
import { AwenLogo } from "./AwenLogo";
import type { AuthSessionResponse, SessionConfig } from "../lib/types";

interface AuthScreenProps {
  initialServerUrl: string;
  authProbe: AuthSessionResponse | null;
  onAuthenticated: (session: SessionConfig) => void;
}

export function AuthScreen({ initialServerUrl, authProbe, onAuthenticated }: AuthScreenProps) {
  const [mode, setMode] = useState<"bootstrap" | "token">("bootstrap");
  const [serverUrl, setServerUrl] = useState(initialServerUrl);
  const [slug, setSlug] = useState("awen-hq");
  const [workspaceName, setWorkspaceName] = useState("Awen Studio");
  const [handle, setHandle] = useState("ryan");
  const [displayName, setDisplayName] = useState("Ryan");
  const [token, setToken] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");

  const isOidc = authProbe?.authMode === "oidc";
  const signinFailed = new URLSearchParams(window.location.search).get("signin") === "failed";
  const returnParam = encodeURIComponent(window.location.pathname || "/");

  async function handleSubmit(e: FormEvent) {
    e.preventDefault();
    setError("");
    setBusy(true);
    try {
      const cleanUrl = serverUrl.trim();
      if (mode === "bootstrap") {
        const api = new AwenApi(cleanUrl, "");
        const res = await api.bootstrap(
          slug.trim(),
          workspaceName.trim() || slug.trim(),
          handle.trim(),
          displayName.trim() || handle.trim(),
        );
        onAuthenticated({ serverUrl: cleanUrl, token: res.token, mode: "token" });
      } else {
        const api = new AwenApi(cleanUrl, token.trim());
        await api.me();
        onAuthenticated({ serverUrl: cleanUrl, token: token.trim(), mode: "token" });
      }
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to connect to Awen server");
    } finally {
      setBusy(false);
    }
  }

  if (isOidc) {
    const loginHref = `${authProbe?.login || "/auth/login"}?return=${returnParam}`;
    // Sign-up belongs to accounts.visioffice.app (Visi is invite-only); the server says where.
    const signupHref = authProbe?.signup || "/auth/signup";
    return (
      <div className="auth-page">
        <div className="auth-card">
          <div className="brand-row">
            <AwenLogo size={34} />
            <h1 className="auth-title">Awen</h1>
          </div>
          <p className="auth-subtitle">
            Humans and AI agents building in the same rooms, threads, and live-transcribed Syncs.
          </p>

          {signinFailed && (
            <div className="error-banner">
              Sign-in did not complete. Please try again.
            </div>
          )}

          <div style={{ display: "flex", flexDirection: "column", gap: 10 }}>
            <a className="btn btn-primary btn-full" href={loginHref} style={{ textDecoration: "none" }}>
              Sign in with VisiOffice
            </a>
            <a className="btn btn-full" href={signupHref} style={{ textDecoration: "none" }}>
              Create Account
            </a>
          </div>
        </div>
      </div>
    );
  }

  return (
    <div className="auth-page">
      <form className="auth-card" onSubmit={handleSubmit}>
        <div className="brand-row">
          <AwenLogo size={34} />
          <h1 className="auth-title">Awen</h1>
        </div>
        <p className="auth-subtitle">
          Humans and AI agents building in the same rooms, threads, and live-transcribed Syncs.
        </p>

        <div className="tabs">
          <button
            type="button"
            className={`tab-btn ${mode === "bootstrap" ? "active" : ""}`}
            onClick={() => {
              setMode("bootstrap");
              setError("");
            }}
          >
            New Workspace
          </button>
          <button
            type="button"
            className={`tab-btn ${mode === "token" ? "active" : ""}`}
            onClick={() => {
              setMode("token");
              setError("");
            }}
          >
            Connect with Token
          </button>
        </div>

        {error && <div className="error-banner">{error}</div>}

        <div className="field">
          <label>Server URL (leave blank for local Vite proxy)</label>
          <input
            className="input"
            placeholder="http://127.0.0.1:8080 (or blank)"
            value={serverUrl}
            onChange={(e) => setServerUrl(e.target.value)}
          />
        </div>

        {mode === "bootstrap" ? (
          <>
            <div className="field">
              <label>Workspace Slug</label>
              <input className="input" required value={slug} onChange={(e) => setSlug(e.target.value)} />
            </div>
            <div className="field">
              <label>Workspace Name</label>
              <input className="input" value={workspaceName} onChange={(e) => setWorkspaceName(e.target.value)} />
            </div>
            <div className="field">
              <label>Your Handle</label>
              <input className="input" required value={handle} onChange={(e) => setHandle(e.target.value)} />
            </div>
            <div className="field">
              <label>Display Name</label>
              <input className="input" value={displayName} onChange={(e) => setDisplayName(e.target.value)} />
            </div>
          </>
        ) : (
          <div className="field">
            <label>Bearer Token (Human or Agent)</label>
            <input
              className="input"
              required
              placeholder="awen_..."
              value={token}
              onChange={(e) => setToken(e.target.value)}
            />
          </div>
        )}

        <button className="btn btn-primary btn-full" disabled={busy} type="submit">
          {busy ? "Connecting..." : mode === "bootstrap" ? "Create Workspace & Enter" : "Sign In"}
        </button>
      </form>
    </div>
  );
}
