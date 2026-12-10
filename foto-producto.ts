// Supabase Edge Function: foto-producto
// Dos modos (solo administrador):
//  - { pid, origen }        descarga la imagen de esa dirección y la asigna al producto.
//  - { pid, buscar: true }  busca la foto en el catálogo público de Biggie por el nombre del
//                           producto, elige la más parecida (con Gemini si hay clave) y la asigna.
// La imagen se copia al almacenamiento propio (bucket "productos").
import { createClient } from "jsr:@supabase/supabase-js@2";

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
async function candidatos(nombre: string): Promise<Cand[]> {
  const n = norm(nombre);
  const sinEnvase = n.replace(/\b(botellita|botella|retornable|lata|latita|vaso|grande|chica|chico)\b/g, " ").replace(/\s+/g, " ").trim();
  const soloNum = n.replace(/(\d+(?:[.,]\d+)?)\s*(l|lt|lts|litros?|ml|cc)\b/g, "$1").replace(/\s+/g, " ").trim();
  const enMl = n.replace(/(\d+(?:[.,]\d+)?)\s*(l|lt|lts|litros?)\b/g, (_m, x) => String(Math.round(parseFloat(x.replace(",", ".")) * 1000))).replace(/\s+/g, " ").trim();
  const qs = [n, soloNum, enMl, sinEnvase, n.split(/\s+/).slice(0, 2).join(" ")].filter((v, i, a) => v && a.indexOf(v) === i);
  const vistos = new Map<string, Cand>();
  for (const q of qs) {
    try {
      const r = await fetch(`https://api.app.biggie.com.py/api/articles?take=15&skip=0&query=${encodeURIComponent(q)}`, { headers: { "User-Agent": "Mozilla/5.0" } });
      if (!r.ok) continue;
      const j = await r.json();
      for (const it of j.items ?? []) {
        const imgs: string[] = (it.images ?? []).map((i: { src: string }) => i.src).filter(Boolean);
        const src = imgs.find((s) => /\/300\//.test(s)) ?? imgs[0];
        if (src && !vistos.has(it.code)) vistos.set(it.code, { nombre: it.name, src });
      }
    } catch { /* sigue con la próxima búsqueda */ }
    if (vistos.size >= 30) break;
  }
  return [...vistos.values()].slice(0, 30);
}

let metodo = "simple";
async function elegir(nombre: string, cands: Cand[]): Promise<number> {
  const key = Deno.env.get("GEMINI_API_KEY");
  if (key) {
    const lista = cands.map((c, i) => `${i}: ${c.nombre}`).join("\n");
    const prompt = `Producto de una despensa en Paraguay: "${nombre}".\nOpciones del catálogo de un supermercado:\n${lista}\nElegí la opción que sea el MISMO producto (misma marca, variedad y tamaño o envase lo más parecido posible). Si el nombre no dice zero, light, sin azúcar, reducida, sabor u otra variante, preferí la versión original o clásica. Evitá packs de varias unidades si hay una opción de una sola unidad. Si ninguna es la misma marca y tipo de producto, respondé -1.\nRespondé solo JSON: {"indice": número}`;
    const modelos = (Deno.env.get("GEMINI_MODEL") ?? "gemini-3.5-flash,gemini-3.5-flash-lite,gemini-2.5-flash").split(",").map((m) => m.trim());
    for (const model of modelos) {
      try {
        const r = await fetch(`https://generativelanguage.googleapis.com/v1beta/models/${model}:generateContent`, {
          method: "POST", headers: { "Content-Type": "application/json", "x-goog-api-key": key },
          body: JSON.stringify({ contents: [{ parts: [{ text: prompt }] }], generationConfig: { responseMimeType: "application/json", temperature: 0 } }),
        });
        if (!r.ok) continue;
        const g = await r.json();
        const txt = (g.candidates?.[0]?.content?.parts ?? []).map((p: { text?: string }) => p.text ?? "").join("");
        const i = Number(JSON.parse(txt).indice);
        if (Number.isInteger(i) && i >= -1 && i < cands.length) { metodo = model; return i; }
      } catch { /* prueba el siguiente modelo o el método simple */ }
    }
  }
  // Método simple: más palabras y medidas en común
  const t = tokens(nombre);
  let mejor = -1, puntos = 0;
  cands.forEach((c, i) => {
    const tc = tokens(c.nombre);
    let p = 0;
    t.forEach((w) => { if (tc.has(w)) p += /^\d+$/.test(w) ? 2 : 1; });
    for (const v of ["zero", "light", "reducida", "azucar", "azucares", "sabor", "limon", "pomelo", "pack"]) if (tc.has(v) && !t.has(v)) p -= 2;
    if (p > puntos) { puntos = p; mejor = i; }
  });
  return puntos >= 2 ? mejor : -1;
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
      const { data: p } = await user.from("productos").select("nombre").eq("id", pid).single();
      if (!p) return json({ error: "Producto no encontrado." }, 404);
      const cands = await candidatos(p.nombre);
      if (!cands.length) return json({ encontrada: false, error: "No se encontraron fotos para ese nombre." });
      const i = await elegir(p.nombre, cands);
      if (i < 0) return json({ encontrada: false, error: "No apareció una foto que coincida con ese producto." });
      origen = cands[i].src; fuente = cands[i].nombre;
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
