// Supabase Edge Function: foto-producto
// Dos modos (solo administrador):
//  - { pid, origen }        descarga la imagen de esa dirección y la asigna al producto.
//  - { pid, buscar: true }  busca la foto en el catálogo público de Biggie por el nombre del
//                           producto, descarta otras medidas o envases, elige con Gemini y
//                           además mira la imagen para confirmar que es el producto correcto.
// La imagen se copia al almacenamiento propio (bucket "productos").
import { createClient } from "jsr:@supabase/supabase-js@2";
import { encodeBase64 } from "jsr:@std/encoding@1/base64";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, s = 200) =>
  new Response(JSON.stringify(b), { status: s, headers: { ...cors, "Content-Type": "application/json" } });

const norm = (s: string) => s.normalize("NFD").replace(/[̀-ͯ]/g, "").toLowerCase();
// Tokens comparables: "2 L" -> 2000, "2.000 ml" -> 2000, "269ml" -> 269
function tokens(s: string): Set<string> {
  let t = norm(s).replace(/(\d)\.(\d{3})/g, "$1$2").replace(/(\d+)\s*(ml|cc)\b/g, "$1 ").replace(/(\d+(?:,\d+)?)\s*(l|lt|lts|litros?)\b/g, (_m, n) => String(Math.round(parseFloat(n.replace(",", ".")) * 1000)) + " ");
  t = t.replace(/[^a-z0-9 ]/g, " ");
  return new Set(t.split(/\s+/).filter((w) => w.length > 1 && !["de", "la", "el", "en", "con", "x", "uni", "un", "unidad", "unidades"].includes(w)));
}

type Cand = { nombre: string; src: string };
async function buscarBiggie(q: string, vistos: Map<string, Cand>) {
  try {
    const r = await fetch(`https://api.app.biggie.com.py/api/articles?take=10&skip=0&query=${encodeURIComponent(q)}`, { headers: { "User-Agent": "Mozilla/5.0" } });
    if (!r.ok) return;
    const j = await r.json();
    for (const it of j.items ?? []) {
      const imgs: string[] = (it.images ?? []).map((i: { src: string }) => i.src).filter(Boolean);
      const src = imgs.find((s) => /\/300\//.test(s)) ?? imgs[0];
      if (src && !vistos.has(it.code)) vistos.set(it.code, { nombre: it.name, src });
    }
  } catch { /* sigue con la próxima búsqueda */ }
}
async function candidatos(nombre: string, categoria: string): Promise<Cand[]> {
  const n = norm(nombre);
  const sinMedida = n.replace(/(\d+(?:[.,]\d+)?)\s*(l|lt|lts|litros?|ml|cc|g|gr|kg|u)\b/g, " ").replace(/\s+/g, " ").trim();
  const sinEnvase = n.replace(/\b(botellita|botella|retornable|lata|latita|vaso|grande|chica|chico)\b/g, " ").replace(/\s+/g, " ").trim();
  const soloNum = n.replace(/(\d+(?:[.,]\d+)?)\s*(l|lt|lts|litros?|ml|cc)\b/g, "$1").replace(/\s+/g, " ").trim();
  const enMl = n.replace(/(\d+(?:[.,]\d+)?)\s*(l|lt|lts|litros?)\b/g, (_m, x) => String(Math.round(parseFloat(x.replace(",", ".")) * 1000))).replace(/\s+/g, " ").trim();
  const pal = sinMedida.replace(/\b(botellita|botella|retornable|lata|latita)\b/g, " ").split(/\s+/).filter(Boolean);
  const tipo = /cerveza/i.test(categoria) ? "cerveza " : "";
  const qs = [n, enMl, sinMedida, tipo + pal.slice(0, 3).join(" "), pal.slice(0, 2).join(" ")]
    .map((v) => v.trim()).filter((v, i, a) => v && a.indexOf(v) === i);
  const vistos = new Map<string, Cand>();
  for (const q of qs) { await buscarBiggie(q, vistos); if (vistos.size >= 20) break; }
  return [...vistos.values()].slice(0, 25);
}

// Reglas duras: misma medida y mismo tipo de envase (lata / botella)
function compatible(nombre: string, cand: string): boolean {
  const a = norm(nombre), b = norm(cand).replace(/(\d)\.(\d{3})/g, "$1$2");
  const ml = (s: string) => { const m = s.match(/(\d+(?:[.,]\d+)?)\s*(ml|cc|l|lt|lts|litros?)\b/); if (!m) return null; const v = parseFloat(m[1].replace(",", ".")); return /^(ml|cc)$/.test(m[2]) ? Math.round(v) : Math.round(v * 1000); };
  const ma = ml(a), mb = ml(b);
  if (ma && mb && Math.abs(ma - mb) > 15) return false;
  const lata = (s: string) => /\blata|latita\b/.test(s), bot = (s: string) => /\bbotell|retornable|abre facil\b/.test(s);
  if (lata(a) && bot(b)) return false;
  if (bot(a) && lata(b)) return false;
  if (/\bpack|x\s?\d+\s?(uni|un)\b/.test(b) && !/\bpack\b/.test(a)) return false;
  return true;
}

async function gemini(parts: unknown[]): Promise<string | null> {
  const key = Deno.env.get("GEMINI_API_KEY");
  if (!key) return null;
  const modelos = (Deno.env.get("GEMINI_MODEL") ?? "gemini-3.5-flash,gemini-3.5-flash-lite,gemini-2.5-flash").split(",").map((m) => m.trim());
  for (const model of modelos) {
    try {
      const r = await fetch(`https://generativelanguage.googleapis.com/v1beta/models/${model}:generateContent`, {
        method: "POST", headers: { "Content-Type": "application/json", "x-goog-api-key": key },
        body: JSON.stringify({ contents: [{ parts }], generationConfig: { responseMimeType: "application/json", temperature: 0 } }),
      });
      if (!r.ok) continue;
      const g = await r.json();
      metodo = model;
      return (g.candidates?.[0]?.content?.parts ?? []).map((p: { text?: string }) => p.text ?? "").join("");
    } catch { /* siguiente modelo */ }
  }
  return null;
}

let metodo = "simple";
// Devuelve los índices de las mejores opciones, de la más a la menos probable
async function ordenar(nombre: string, cands: Cand[]): Promise<number[]> {
  const lista = cands.map((c, i) => `${i}: ${c.nombre}`).join("\n");
  const txt = await gemini([{ text: `Producto de una despensa en Paraguay: "${nombre}".\nOpciones del catálogo de un supermercado:\n${lista}\nOrdená hasta 3 opciones que sean el MISMO producto: misma marca, misma variedad (Ultra, Zero, Cero, Sub Zero, Chopp, light, sabor… solo si el nombre la dice), mismo envase (lata o botella) y mismo tamaño. Si el nombre no dice una variante, preferí la versión original o clásica. Nunca elijas packs si el producto es una unidad. Si ninguna es el mismo producto, devolvé una lista vacía.\nRespondé solo JSON: {"indices": [números]}` }]);
  if (txt) {
    try {
      const v = (JSON.parse(txt).indices ?? []).map(Number).filter((i: number) => Number.isInteger(i) && i >= 0 && i < cands.length);
      return v;
    } catch { /* método simple */ }
  }
  metodo = "simple";
  const t = tokens(nombre);
  return cands.map((c, i) => {
    const tc = tokens(c.nombre); let p = 0;
    t.forEach((w) => { if (tc.has(w)) p += /^\d+$/.test(w) ? 2 : 1; });
    for (const v of ["zero", "cero", "ultra", "light", "reducida", "azucar", "azucares", "sabor", "limon", "pomelo", "pack"]) if (tc.has(v) && !t.has(v)) p -= 2;
    return { i, p };
  }).filter((x) => x.p >= 3).sort((a, b) => b.p - a.p).slice(0, 3).map((x) => x.i);
}

// Mira la imagen y confirma que es el producto (marca, variedad, envase, tamaño)
async function verificar(nombre: string, src: string): Promise<boolean | null> {
  try {
    const r = await fetch(src, { headers: { "User-Agent": "Mozilla/5.0" } });
    const tipo = (r.headers.get("content-type") ?? "").split(";")[0].trim();
    if (!r.ok || !/^image\//.test(tipo)) return false;
    const buf = new Uint8Array(await r.arrayBuffer());
    if (buf.byteLength > 1500000) return null;
    const txt = await gemini([
      { inline_data: { mime_type: tipo, data: encodeBase64(buf) } },
      { text: `¿Esta foto muestra el producto "${nombre}"? Fijate en la marca, la variedad, si es lata o botella y que no sea un pack de varias unidades. Respondé solo JSON: {"coincide": true|false, "motivo": "breve"}` },
    ]);
    if (!txt) return null;
    return JSON.parse(txt).coincide === true;
  } catch { return null; }
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  try {
    const url = Deno.env.get("SUPABASE_URL")!;
    const user = createClient(url, (Deno.env.get("SUPABASE_ANON_KEY") ?? Deno.env.get("SUPABASE_PUBLISHABLE_KEY"))!, {
      global: { headers: { Authorization: req.headers.get("Authorization") ?? "" } },
    });
    const { data: esAdmin } = await user.rpc("es_admin");
    if (!esAdmin) return json({ error: "Solo el administrador puede cambiar fotos." }, 401);

    const body = await req.json();
    const pid: string = body.pid;
    let origen: string = body.origen ?? "";
    let fuente = "";
    if (!pid) return json({ error: "Falta el producto." }, 400);

    if (body.buscar) {
      const { data: p } = await user.from("productos").select("nombre,categoria").eq("id", pid).single();
      if (!p) return json({ error: "Producto no encontrado." }, 404);
      const todos = await candidatos(p.nombre, p.categoria ?? "");
      const cands = todos.filter((c) => compatible(p.nombre, c.nombre));
      if (!cands.length) return json({ encontrada: false, error: "No se encontró en el catálogo una foto de ese producto. Subila desde Editar → Subir foto." });
      const orden = await ordenar(p.nombre, cands);
      // Verificar la imagen con IA solo si se activa VERIFICAR_FOTO=1 (consume más recursos)
      for (const i of orden.slice(0, 2)) {
        const ok = Deno.env.get("VERIFICAR_FOTO") === "1" ? await verificar(p.nombre, cands[i].src) : true;
        if (ok !== false) { origen = cands[i].src; fuente = cands[i].nombre; break; }
      }
      if (!origen) return json({ encontrada: false, error: "No apareció una foto que coincida con ese producto. Subila desde Editar → Subir foto." });
    }
    if (!/^https:\/\//.test(origen)) return json({ error: "La dirección de la imagen no es válida." }, 400);

    const r = await fetch(origen, { headers: { "User-Agent": "Mozilla/5.0 (despensa-santa-clara)" } });
    const tipo = (r.headers.get("content-type") ?? "").split(";")[0].trim();
    if (!r.ok || !/^image\/(jpeg|png|webp)$/.test(tipo)) return json({ error: `No se pudo descargar la imagen (${r.status} ${tipo}).` }, 422);
    const buf = new Uint8Array(await r.arrayBuffer());
    if (buf.byteLength > 3 * 1024 * 1024) return json({ error: "La imagen pesa más de 3 MB." }, 413);

    const srv = createClient(url, (Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? Deno.env.get("SUPABASE_SECRET_KEY"))!);
    const ext = tipo === "image/png" ? "png" : tipo === "image/webp" ? "webp" : "jpg";
    const path = `${pid}-${Date.now()}.${ext}`;
    const up = await srv.storage.from("productos").upload(path, buf, { contentType: tipo, upsert: true });
    if (up.error) return json({ error: "No se pudo guardar: " + up.error.message }, 500);
    const pub = srv.storage.from("productos").getPublicUrl(path).data.publicUrl;
    const { error } = await user.rpc("set_foto_producto", { pid, url: pub });
    if (error) return json({ error: error.message }, 500);
    return json({ encontrada: true, url: pub, fuente, metodo, opciones: body.buscar ? undefined : undefined });
  } catch (e) {
    return json({ error: String((e as Error).message ?? e) }, 500);
  }
});
