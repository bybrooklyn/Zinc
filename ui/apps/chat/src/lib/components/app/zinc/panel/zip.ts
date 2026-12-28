// A zip of files as they are (stored, not packed), enough for every unzipper.
const TABLE = Uint32Array.from({ length: 256 }, (_, n) => {
	for (let k = 0; k < 8; k++) n = n & 1 ? 0xedb88320 ^ (n >>> 1) : n >>> 1;
	return n >>> 0;
});
export function crc32(data: Uint8Array): number {
	let c = 0xffffffff;
	for (const b of data) c = TABLE[(c ^ b) & 0xff] ^ (c >>> 8);
	return (c ^ 0xffffffff) >>> 0;
}

/** a name that stays inside the folder it is unpacked into */
export const safeName = (path: string) => path.split(/[/\\]+/).filter((p) => p && p !== '.' && p !== '..').join('/');

const record = (size: number, fill: (v: DataView) => void) => {
	const v = new DataView(new ArrayBuffer(size));
	fill(v);
	return new Uint8Array(v.buffer);
};

export function zip(files: { name: string; data: Uint8Array }[]): Uint8Array<ArrayBuffer> {
	const parts: Uint8Array[] = [];
	const central: Uint8Array[] = [];
	let at = 0;
	for (const f of files) {
		const name = new TextEncoder().encode(safeName(f.name));
		if (!name.length) continue;
		const crc = crc32(f.data);
		// version, the UTF-8 flag, stored, 1980-01-01, checksum, both sizes, name length
		const common = (v: DataView, o: number) => {
			v.setUint16(o, 20, true);
			v.setUint16(o + 2, 0x0800, true);
			v.setUint16(o + 8, 0x21, true);
			v.setUint32(o + 10, crc, true);
			v.setUint32(o + 14, f.data.length, true);
			v.setUint32(o + 18, f.data.length, true);
			v.setUint16(o + 22, name.length, true);
		};
		const local = record(30, (v) => (v.setUint32(0, 0x04034b50, true), common(v, 4)));
		central.push(record(46, (v) => (v.setUint32(0, 0x02014b50, true), v.setUint16(4, 20, true), common(v, 6), v.setUint32(42, at, true))), name);
		parts.push(local, name, f.data);
		at += local.length + name.length + f.data.length;
	}
	const size = central.reduce((n, p) => n + p.length, 0);
	const end = record(22, (v) => {
		v.setUint32(0, 0x06054b50, true);
		v.setUint16(8, central.length / 2, true);
		v.setUint16(10, central.length / 2, true);
		v.setUint32(12, size, true);
		v.setUint32(16, at, true);
	});
	const all = [...parts, ...central, end];
	const out = new Uint8Array(all.reduce((n, p) => n + p.length, 0));
	let o = 0;
	for (const p of all) {
		out.set(p, o);
		o += p.length;
	}
	return out;
}
