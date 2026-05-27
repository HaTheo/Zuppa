/**
 * Zuppa — HTML5 parser (WASM).
 *
 * ```ts
 * import { Zuppa } from 'zuppa';
 *
 * const parser = await Zuppa.load();
 * const doc = parser.parse('<div class="hello">world</div>');
 * // doc = { mode: "document", children: [{ type: "element", tag: "html", ... }] }
 *
 * const frag = parser.parseFragment('<b>bold</b>', 'div');
 * // frag = { mode: "fragment", children: [{ type: "element", tag: "b", ... }] }
 * ```
 */

// ── Types ────────────────────────────────────────────────────────────

export interface ZuppaDocument {
  mode: 'document' | 'fragment';
  children: ZuppaNode[];
}

export type ZuppaNode = ZuppaElement | ZuppaText | ZuppaComment;

export interface ZuppaElement {
  type: 'element';
  tag: string;
  attrs: Record<string, string>;
  children: ZuppaNode[];
}

export interface ZuppaText {
  type: 'text';
  content: string;
}

export interface ZuppaComment {
  type: 'comment';
  content: string;
}

// ── WASM exports shape ───────────────────────────────────────────────

interface ZuppaWasmExports {
  memory: WebAssembly.Memory;
  zuppa_version(): number;
  zuppa_alloc(len: number): number;
  zuppa_free(ptr: number, len: number): void;
  zuppa_parse(html_ptr: number, html_len: number): number;
  zuppa_parse_fragment(
    html_ptr: number,
    html_len: number,
    ctx_ptr: number,
    ctx_len: number,
  ): number;
  zuppa_result_ptr(): number;
  zuppa_result_len(): number;
  zuppa_result_free(): void;
}

// ── Parser class ─────────────────────────────────────────────────────

export class Zuppa {
  private wasm: ZuppaWasmExports;
  private encoder = new TextEncoder();
  private decoder = new TextDecoder();

  private constructor(wasm: ZuppaWasmExports) {
    this.wasm = wasm;
  }

  /** Load the WASM module. Accepts a URL, file path, or ArrayBuffer. */
  static async load(
    source?: string | URL | ArrayBuffer | BufferSource,
  ): Promise<Zuppa> {
    let wasmBytes: BufferSource;

    if (source === undefined) {
      // Default: look for zuppa.wasm next to this module
      const url = new URL('zuppa.wasm', import.meta.url);
      const resp = await fetch(url);
      wasmBytes = await resp.arrayBuffer();
    } else if (source instanceof ArrayBuffer || ArrayBuffer.isView(source)) {
      wasmBytes = source;
    } else {
      // string or URL
      if (
        typeof globalThis.process !== 'undefined' &&
        typeof globalThis.process.versions?.node === 'string'
      ) {
        // Node.js: read from filesystem
        const fs = await import('fs');
        wasmBytes = fs.readFileSync(source.toString());
      } else {
        const resp = await fetch(source);
        wasmBytes = await resp.arrayBuffer();
      }
    }

    const { instance } = await WebAssembly.instantiate(wasmBytes, {});
    return new Zuppa(instance.exports as unknown as ZuppaWasmExports);
  }

  /** Parser version. */
  get version(): number {
    return this.wasm.zuppa_version();
  }

  /** Parse a full HTML document. */
  parse(html: string): ZuppaDocument {
    const [ptr, len] = this.writeStr(html);
    try {
      const ok = this.wasm.zuppa_parse(ptr, len);
      if (!ok) throw new Error('Zuppa: parse failed');
      return this.readResult();
    } finally {
      this.wasm.zuppa_free(ptr, len);
    }
  }

  /** Parse an HTML fragment with a context element (like innerHTML). */
  parseFragment(html: string, contextElement: string): ZuppaDocument {
    const [hp, hl] = this.writeStr(html);
    const [cp, cl] = this.writeStr(contextElement);
    try {
      const ok = this.wasm.zuppa_parse_fragment(hp, hl, cp, cl);
      if (!ok) throw new Error('Zuppa: fragment parse failed');
      return this.readResult();
    } finally {
      this.wasm.zuppa_free(hp, hl);
      this.wasm.zuppa_free(cp, cl);
    }
  }

  private writeStr(s: string): [number, number] {
    const encoded = this.encoder.encode(s);
    const ptr = this.wasm.zuppa_alloc(encoded.byteLength);
    if (!ptr) throw new Error('Zuppa: allocation failed');
    const mem = new Uint8Array(this.wasm.memory.buffer);
    mem.set(encoded, ptr);
    return [ptr, encoded.byteLength];
  }

  private readResult(): ZuppaDocument {
    const ptr = this.wasm.zuppa_result_ptr();
    const len = this.wasm.zuppa_result_len();
    const mem = new Uint8Array(this.wasm.memory.buffer);
    const json = this.decoder.decode(mem.slice(ptr, ptr + len));
    this.wasm.zuppa_result_free();
    return JSON.parse(json) as ZuppaDocument;
  }
}
