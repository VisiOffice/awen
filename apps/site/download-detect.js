(() => {
  const REPO = "VisiOffice/awen";
  const CACHE_KEY = "awen_latest_release_v1";
  const CACHE_TTL_MS = 10 * 60 * 1000;

  // Without a version (before GitHub answers, or when it does not), every link
  // goes to the latest release page and no version or file size is shown.
  function buildTargets(ver, sizes = {}) {
    const latestPage = `https://github.com/${REPO}/releases/latest`;
    const base = ver ? `https://github.com/${REPO}/releases/download/v${ver}` : "";
    const releasePage = ver ? `https://github.com/${REPO}/releases/tag/v${ver}` : latestPage;
    const tag = ver ? `v${ver}` : "";
    // A platform gets a direct link only when the release has its file.
    const has = (plat) => Boolean(ver && sizes[plat]);
    const meta = (...parts) => parts.filter(Boolean).join(" · ");

    const win = has("windows");
    const mac = has("macos");
    const lin = has("linux");

    return {
      version: ver || "",
      releasePage,
      windows: {
        id: "windows",
        name: "Windows",
        cta: "Download for Windows",
        url: win ? `${base}/awen-desktop-${ver}-windows-x64-setup.exe` : releasePage,
        meta: meta(tag, "Windows 10/11 (x64)", win && sizes.windows, "Signed native installer"),
        btnLabel: win ? `Windows Installer (.exe · ${sizes.windows})` : "Windows Installer (.exe)",
        altLabel: win ? "Portable .zip" : "All release files",
        altUrl: win ? `${base}/awen-desktop-${ver}-windows-x64.zip` : releasePage,
        others: "macOS, Linux & Web",
      },
      macos: {
        id: "macos",
        name: "macOS",
        cta: "Download for macOS",
        url: mac ? `${base}/awen-desktop-${ver}-macos-arm64.dmg` : releasePage,
        meta: meta(tag, "macOS Apple Silicon (M1–M4)", mac && sizes.macos, ".dmg"),
        btnLabel: mac ? `macOS DMG (${sizes.macos})` : "macOS DMG",
        altLabel: "All release files",
        altUrl: releasePage,
        others: "Windows, Linux & Web",
      },
      linux: {
        id: "linux",
        name: "Linux",
        cta: "Download for Linux",
        url: lin ? `${base}/awen-desktop-${ver}-x86_64.AppImage` : releasePage,
        meta: meta(tag, "Linux x86_64", lin && sizes.linux, "AppImage"),
        btnLabel: lin ? `Linux AppImage (${sizes.linux})` : "Linux AppImage",
        altLabel: lin ? "Tarball with install.sh" : "All release files",
        altUrl: lin ? `${base}/awen-desktop-${ver}-linux-x86_64.tar.gz` : releasePage,
        others: "Windows, macOS & Web",
      },
      mobile: {
        id: "mobile",
        name: "Mobile",
        cta: "Open Awen Web App",
        file: "chat.visioffice.app",
        url: "https://chat.visioffice.app",
        meta: "Mobile browser ready now · Native iOS & Android builds coming soon",
        altLabel: "Desktop downloads",
        altUrl: "./download.html",
        others: "Windows, macOS & Linux desktop",
      },
    };
  }

  function formatMB(bytes) {
    if (!bytes || bytes <= 0) return "";
    return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
  }

  function detectOS() {
    const uad = navigator.userAgentData && typeof navigator.userAgentData.platform === "string"
      ? navigator.userAgentData.platform.toLowerCase()
      : "";
    const plat = (navigator.platform || "").toLowerCase();
    const ua = (navigator.userAgent || "").toLowerCase();
    const touchMac = plat === "macintel" && navigator.maxTouchPoints > 1;

    if (touchMac || /iphone|ipad|ipod|android/.test(ua) || uad === "android" || uad === "ios") {
      return "mobile";
    }
    if (uad.includes("win") || plat.includes("win") || ua.includes("windows")) {
      return "windows";
    }
    if (uad.includes("mac") || plat.includes("mac") || ua.includes("mac os")) {
      return "macos";
    }
    if (uad.includes("linux") || plat.includes("linux") || ua.includes("linux") || ua.includes("x11")) {
      return "linux";
    }
    return null;
  }

  function apply(targets) {
    const os = detectOS();
    const info = os ? targets[os] : null;

    // 1. Homepage / hero download buttons
    document.querySelectorAll("[data-awen-download-btn]").forEach((el) => {
      if (!info || info.id === "mobile") return;
      el.setAttribute("href", info.url);
      const label = el.querySelector("[data-awen-download-label]");
      if (label) {
        label.textContent = info.cta;
      } else {
        el.textContent = info.cta;
      }
    });

    const heroNote = document.querySelector("[data-awen-download-note]");
    if (heroNote && info) {
      heroNote.innerHTML = "";
      const txt = document.createTextNode(`${info.meta} · Also for `);
      const link = document.createElement("a");
      link.href = "./download.html";
      link.textContent = info.others;
      heroNote.appendChild(txt);
      heroNote.appendChild(link);
    }

    // 2. Dedicated download page banner + cards
    document.querySelectorAll("[data-awen-release-badge]").forEach((el) => {
      el.textContent = targets.version ? `v${targets.version} Available` : "Available";
    });
    document.querySelectorAll("[data-awen-release-link]").forEach((el) => {
      el.setAttribute("href", targets.releasePage);
    });

    const rec = document.getElementById("recommended-download");
    if (rec && info) {
      rec.hidden = false;
      const badge = rec.querySelector("[data-rec-badge]");
      const title = rec.querySelector("[data-rec-title]");
      const meta = rec.querySelector("[data-rec-meta]");
      const primary = rec.querySelector("[data-rec-primary]");
      const secondary = rec.querySelector("[data-rec-secondary]");

      if (badge) badge.textContent = `Detected ${info.name}`;
      if (title) {
        title.textContent = info.id === "mobile"
          ? "Use Awen in your mobile browser"
          : `Awen Desktop for ${info.name}`;
      }
      if (meta) meta.textContent = info.meta;
      if (primary) {
        primary.setAttribute("href", info.url);
        primary.textContent = info.cta;
      }
      if (secondary) {
        secondary.setAttribute("href", info.altUrl);
        secondary.textContent = info.altLabel;
        // No second button when it would only repeat the first one's link.
        secondary.style.display = info.altUrl === info.url ? "none" : "";
      }
    }

    document.querySelectorAll("[data-platform]").forEach((btn) => {
      const plat = btn.getAttribute("data-platform");
      const t = plat ? targets[plat] : null;
      if (t) {
        btn.setAttribute("href", t.url);
        if (t.btnLabel) btn.textContent = t.btnLabel;
      }
      if (info && info.id !== "mobile") {
        btn.classList.toggle("btn-primary", plat === info.id);
      }
    });
  }

  async function refreshFromLatestRelease() {
    try {
      const cachedRaw = sessionStorage.getItem(CACHE_KEY);
      if (cachedRaw) {
        const cached = JSON.parse(cachedRaw);
        if (cached && cached.version && Date.now() - cached.ts < CACHE_TTL_MS) {
          apply(buildTargets(cached.version, cached.sizes));
          return;
        }
      }
    } catch (_) {}

    try {
      const res = await fetch(`https://api.github.com/repos/${REPO}/releases/latest`, {
        headers: { Accept: "application/vnd.github+json" },
      });
      if (!res.ok) return;
      const rel = await res.json();
      if (!rel || typeof rel.tag_name !== "string") return;
      const ver = rel.tag_name.replace(/^v/, "").trim();
      if (!ver) return;

      const assets = Array.isArray(rel.assets) ? rel.assets : [];
      const findAsset = (suffix) => assets.find((a) => a && typeof a.name === "string" && a.name.endsWith(suffix));
      const win = findAsset("-windows-x64-setup.exe");
      const mac = findAsset("-macos-arm64.dmg");
      const lin = findAsset("-x86_64.AppImage");
      // Only switch to latest release once desktop assets exist on it.
      if (!win && !mac && !lin) return;

      const sizes = {
        windows: win ? formatMB(win.size) : "",
        macos: mac ? formatMB(mac.size) : "",
        linux: lin ? formatMB(lin.size) : "",
      };
      try {
        sessionStorage.setItem(CACHE_KEY, JSON.stringify({ version: ver, sizes, ts: Date.now() }));
      } catch (_) {}
      apply(buildTargets(ver, sizes));
    } catch (_) {}
  }

  function init() {
    apply(buildTargets(null));
    refreshFromLatestRelease();
  }

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", init);
  } else {
    init();
  }
})();
