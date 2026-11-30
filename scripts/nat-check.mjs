// NAT type check using the same servers and rules as native/osmium-engine/include/OsmiumNatPunch.h.
// Usage: node scripts/nat-check.mjs [host:port ...]
import dgram from "node:dgram";
import dns from "node:dns/promises";
import crypto from "node:crypto";

const servers = process.argv.slice(2).length
    ? process.argv.slice(2)
    : ["stun.cloudflare.com:3478", "stun.miwifi.com:3478", "stun.qq.com:3478", "stun.l.google.com:19302"];
const MAX_EASY_STEP = 15;

function parseMapped(msg, tid) {
    if (msg.length < 20 || msg.readUInt16BE(0) !== 0x0101 || !msg.subarray(8, 20).equals(tid)) return null;
    const end = Math.min(msg.length, 20 + msg.readUInt16BE(2));
    let fallback = null;
    for (let pos = 20; pos + 4 <= end;) {
        const type = msg.readUInt16BE(pos), len = msg.readUInt16BE(pos + 2), v = pos + 4;
        if (v + len > end) break;
        if (len >= 8 && msg[v + 1] === 0x01) {
            if (type === 0x0020) {
                const port = msg.readUInt16BE(v + 2) ^ 0x2112;
                const ip = [0x21, 0x12, 0xa4, 0x42].map((k, i) => msg[v + 4 + i] ^ k).join(".");
                return { ip, port };
            }
            if (type === 0x0001) fallback = { ip: [...msg.subarray(v + 4, v + 8)].join("."), port: msg.readUInt16BE(v + 2) };
        }
        pos = v + ((len + 3) & ~3);
    }
    return fallback;
}

function classify(obs) {
    if (obs.length < 2) return { kind: "unknown" };
    const sameIp = obs.every(o => o.ip === obs[0].ip);
    const samePort = obs.every(o => o.port === obs[0].port);
    if (sameIp && samePort) return { kind: "cone" };
    if (!sameIp) return { kind: "sym-hard" };
    const seq = [...obs].sort((a, b) => a.seq - b.seq);
    let sumP = 0, sumS = 0, sign = 0;
    for (let i = 1; i < seq.length; i++) {
        const dp = seq[i].port - seq[i - 1].port, ds = seq[i].seq - seq[i - 1].seq;
        if (dp === 0 || Math.abs(dp) > MAX_EASY_STEP * ds) return { kind: "sym-hard" };
        const s = Math.sign(dp);
        if (sign && s !== sign) return { kind: "sym-hard" };
        sign = s; sumP += dp; sumS += ds;
    }
    return { kind: "sym-easy", delta: Math.round(sumP / sumS) || sign };
}

const sock = dgram.createSocket("udp4");
await new Promise(r => sock.bind(0, r));
const localPort = sock.address().port;
const tid = crypto.randomBytes(12);
const req = Buffer.concat([Buffer.from([0x00, 0x01, 0x00, 0x00, 0x21, 0x12, 0xa4, 0x42]), tid]);
const targets = [];
for (const [i, s] of servers.entries()) {
    const [host, port = "3478"] = s.split(":");
    try {
        const { address } = await dns.lookup(host, { family: 4 });
        targets.push({ host, ip: address, port: Number(port), seq: i });
    } catch {
        console.log(`  ${host.padEnd(22)} DNS failed`);
    }
}

const obs = [];
sock.on("message", (msg, from) => {
    const t = targets.find(x => x.ip === from.address && x.port === from.port);
    const m = parseMapped(msg, tid);
    if (!t || !m || obs.some(o => o.host === t.host)) return;
    obs.push({ ...m, host: t.host, seq: t.seq });
});
for (let round = 0; round < 3; round++) {
    for (const t of targets) if (!obs.some(o => o.host === t.host)) sock.send(req, t.port, t.ip);
    await new Promise(r => setTimeout(r, 400));
}
sock.close();

console.log(`local port ${localPort}`);
for (const t of targets) {
    const o = obs.find(x => x.host === t.host);
    console.log(`  ${t.host.padEnd(22)} ${o ? `${o.ip}:${o.port}` : "no reply"}`);
}
const r = classify(obs);
console.log(`NAT: ${r.kind}${r.delta ? ` (delta ${r.delta > 0 ? "+" : ""}${r.delta})` : ""}`);
