export interface DraftEntry {
  text: string;
  updatedAt: number;
}

export type DraftMap = Record<string, DraftEntry>;

const DRAFTS_STORAGE_KEY = "awen_drafts_v1";

export function channelDraftKey(channelId: string): string {
  return `ch:${channelId}`;
}

export function threadDraftKey(rootId: string): string {
  return `thread:${rootId}`;
}

export function loadDrafts(): DraftMap {
  try {
    const raw = localStorage.getItem(DRAFTS_STORAGE_KEY);
    if (!raw) return {};
    const parsed = JSON.parse(raw) as unknown;
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return {};
    const out: DraftMap = {};
    for (const [key, val] of Object.entries(parsed as Record<string, unknown>)) {
      if (
        typeof key === "string" &&
        val &&
        typeof val === "object" &&
        typeof (val as Partial<DraftEntry>).text === "string" &&
        (val as Partial<DraftEntry>).text!.trim().length > 0
      ) {
        const rawTs = (val as Partial<DraftEntry>).updatedAt;
        const updatedAt = typeof rawTs === "number" && Number.isFinite(rawTs) ? rawTs : Date.now();
        out[key] = { text: (val as DraftEntry).text, updatedAt };
      }
    }
    return out;
  } catch {
    return {};
  }
}

export function persistDrafts(drafts: DraftMap): void {
  try {
    const cleaned: DraftMap = {};
    let count = 0;
    for (const [key, entry] of Object.entries(drafts)) {
      if (entry && entry.text.trim().length > 0) {
        cleaned[key] = { text: entry.text, updatedAt: entry.updatedAt };
        count += 1;
      }
    }
    if (count === 0) {
      localStorage.removeItem(DRAFTS_STORAGE_KEY);
    } else {
      localStorage.setItem(DRAFTS_STORAGE_KEY, JSON.stringify(cleaned));
    }
  } catch {
    // ignore storage quota or restricted storage errors
  }
}

export function getDraftText(drafts: DraftMap, key: string): string {
  return key ? (drafts[key]?.text ?? "") : "";
}

export function hasNonEmptyDraft(drafts: DraftMap, key: string): boolean {
  return Boolean(key && drafts[key] && drafts[key].text.trim().length > 0);
}

export function setDraftEntry(drafts: DraftMap, key: string, text: string): DraftMap {
  if (!key) return drafts;
  if (text.length === 0) {
    return clearDraftEntry(drafts, key);
  }
  const existing = drafts[key];
  if (existing && existing.text === text) return drafts;
  return {
    ...drafts,
    [key]: { text, updatedAt: Date.now() },
  };
}

export function clearDraftEntry(drafts: DraftMap, key: string): DraftMap {
  if (!key || !(key in drafts)) return drafts;
  const copy = { ...drafts };
  delete copy[key];
  return copy;
}

export function pruneBlankDrafts(drafts: DraftMap): DraftMap {
  let changed = false;
  const next: DraftMap = {};
  for (const [key, entry] of Object.entries(drafts)) {
    if (entry.text.trim().length > 0) {
      next[key] = entry;
    } else {
      changed = true;
    }
  }
  return changed ? next : drafts;
}

export function loadDraft(key: string): DraftEntry | null {
  if (!key) return null;
  const all = loadDrafts();
  return all[key] ?? null;
}

export function saveDraft(key: string, text: string): DraftMap {
  const next = setDraftEntry(loadDrafts(), key, text);
  persistDrafts(next);
  return next;
}

export function clearDraft(key: string): DraftMap {
  const next = clearDraftEntry(loadDrafts(), key);
  persistDrafts(next);
  return next;
}
