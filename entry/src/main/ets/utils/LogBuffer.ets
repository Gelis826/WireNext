export interface DiagLogEntry {
  ts: string;
  level: string;
  tag: string;
  message: string;
}

const MAX_ENTRIES: number = 200;

/**
 * Redacts potential WireGuard secrets before storing or displaying logs.
 * Masks PrivateKey / PresharedKey assignments and 44-char base64 key tokens.
 */
export function redactLogText(input: string): string {
  if (!input) {
    return '';
  }
  let out = input;
  out = out.replace(/(PrivateKey|PresharedKey)\s*=\s*[^\r\n]+/gi, '$1 = [REDACTED]');
  out = out.replace(/(private_?key|preshared_?key|psk)["']?\s*[:=]\s*["']?[A-Za-z0-9+/]{40,44}={0,2}["']?/gi, '$1=[REDACTED]');
  return out;
}

function formatClock(): string {
  const d = new Date();
  const pad = (n: number): string => (n < 10 ? `0${n}` : `${n}`);
  return `${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`;
}

class RingLogBuffer {
  private entries: DiagLogEntry[] = [];

  add(level: string, tag: string, rawMessage: string): void {
    const clean = redactLogText(rawMessage).trim();
    if (clean.length === 0) {
      return;
    }
    this.entries.push({
      ts: formatClock(),
      level: level,
      tag: tag,
      message: clean.length > 260 ? `${clean.slice(0, 260)}…` : clean,
    });
    if (this.entries.length > MAX_ENTRIES) {
      this.entries.splice(0, this.entries.length - MAX_ENTRIES);
    }
  }

  getAll(): DiagLogEntry[] {
    return this.entries.slice();
  }

  formatText(): string {
    if (this.entries.length === 0) {
      return '暂无运行日志';
    }
    return this.entries
      .map((e: DiagLogEntry) => `[${e.ts}] [${e.level}] ${e.tag}: ${e.message}`)
      .join('\n');
  }

  clear(): void {
    this.entries = [];
  }
}

export const diagLogs: RingLogBuffer = new RingLogBuffer();
