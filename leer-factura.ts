// Supabase Edge Function: leer-factura
// Recibe la foto de una factura de compra, la lee con Gemini y devuelve los
// productos encontrados, emparejados con el catálogo de la despensa.
import { createClient } from "jsr:@supabase/supabase-js@2";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, s = 200) =>
  new Response(JSON.stringify(b), { status: s, headers: { ...cors, "Content-Type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  try {
    const sb = createClient(Deno.env.get("SUPABASE_URL")!, (Deno.env.get("SUPABASE_ANON_KEY") ?? Deno.env.get("SUPABASE_PUBLISHABLE_KEY"))!, {
      global: { headers: { Authorization: req.headers.get("Authorization") ?? "" } },
    });
    const { data: activo } = await sb.rpc("es_activo");
    if (!activo) return json({ error: "Tu usuario no está habilitado." }, 401);

    const key = Deno.env.get("GEMINI_API_KEY");
    if (!key) return json({ error: "Falta configurar la clave de Gemini (GEMINI_API_KEY) en Supabase." }, 500);
    const modelos = (Deno.env.get("GEMINI_MODEL") ?? "gemini-3.5-flash,gemini-3.5-flash-lite,gemini-2.5-flash").split(",").map((m) => m.trim()).filter(Boolean);

    const { imagen, mime } = await req.json();
    if (!imagen) return json({ error: "No llegó la imagen." }, 400);

    const { data: prods } = await sb.from("productos").select("sku,nombre,categoria").eq("activo", true);
    const catalogo = (prods ?? []).map((p) => `${p.sku} | ${p.nombre} | ${p.categoria}`).join("\n");

    const prompt = `Sos un asistente que lee facturas de compra de una despensa en Paraguay (moneda: guaraníes, los puntos separan miles: "12.500" = 12500).
Leé la factura de la imagen y devolvé SOLO un JSON con esta forma:
{"proveedor": string|null, "numero": string|null, "fecha": "YYYY-MM-DD"|null, "subtotal_general": number|null, "impuestos": number|null, "total": number|null,
 "items": [{"descripcion": string, "cantidad_factura": number, "unidades": number, "precio_unitario": number|null, "subtotal": number|null, "sku": string|null, "confianza": "alta"|"media"|"baja", "nota": string|null}]}
Reglas:
- Una entrada por cada línea de producto de la factura. Ignorá impuestos, descuentos globales y totales.
- "unidades" es la cantidad de unidades sueltas que entran al stock. Si la línea viene en cajas, packs o docenas y el tamaño se ve (ej.: "x12", "CJ 24", "pack 6"), multiplicá. Si no se ve, usá la cantidad tal cual y explicalo en "nota".
- "precio_unitario" es el costo por unidad suelta tal como figura en la línea (subtotal de la línea dividido unidades si hace falta), en guaraníes, sin decimales.
- "sku": el código del producto del catálogo de la despensa que corresponde a esa línea, o null si no hay ninguno parecido. No inventes códigos.
- "impuestos": el monto de IVA/impuestos que la factura suma aparte al final, o null si los precios ya lo incluyen.
- Números siempre como número, sin puntos ni "Gs".
Catálogo de la despensa (código | nombre | categoría):
${catalogo}`;

    const body = JSON.stringify({
      contents: [{ parts: [{ text: prompt }, { inline_data: { mime_type: mime || "image/jpeg", data: imagen } }] }],
      generationConfig: { responseMimeType: "application/json", temperature: 0 },
    });
    // Prueba los modelos en orden: si uno no existe o no tiene cupo gratis, pasa al siguiente.
    let g: any = null, ultimoError = "";
    for (const model of modelos) {
      const r = await fetch(`https://generativelanguage.googleapis.com/v1beta/models/${model}:generateContent`, {
        method: "POST", headers: { "Content-Type": "application/json", "x-goog-api-key": key }, body,
      });
      const resp = await r.json();
      if (r.ok) { g = resp; break; }
      ultimoError = `${model}: ${resp?.error?.message ?? r.status}`;
      if (![404, 429, 400, 403, 503].includes(r.status)) break;
      if (r.status === 400 && !/model|not found|not supported/i.test(ultimoError)) break;
      if (r.status === 403 && !/model|permission/i.test(ultimoError)) break;
    }
    if (!g) return json({ error: "Gemini respondió con error: " + ultimoError }, 502);
    const txt = (g.candidates?.[0]?.content?.parts ?? []).map((p: { text?: string }) => p.text ?? "").join("");
    let out;
    try { out = JSON.parse(txt.replace(/^```json\s*|\s*```$/g, "")); } catch { return json({ error: "No se pudo interpretar la factura. Probá con una foto más nítida." }, 422); }
    // Si la factura suma el IVA aparte, el costo real por unidad lo incluye.
    const items = Array.isArray(out.items) ? out.items : [];
    const suma = items.reduce((a: number, it: any) => a + (Number(it.subtotal) || 0), 0);
    const imp = Number(out.impuestos) || 0, tot = Number(out.total) || 0;
    let f = 1;
    // Si la suma de las líneas ya coincide con el total, los precios ya incluyen el IVA.
    if (suma > 0 && !(tot > 0 && Math.abs(suma - tot) <= tot * 0.01)) {
      if (imp > 0 && imp < suma * 0.3) f = (suma + imp) / suma;
      else if (!out.impuestos && tot > suma * 1.01 && tot < suma * 1.3) f = tot / suma;
    }
    if (f > 1.001) for (const it of items) {
      const sub = Number(it.subtotal), u = Number(it.unidades);
      if (sub > 0 && u > 0) { it.precio_unitario = Math.round(sub * f / u); it.nota = (it.nota ? it.nota + " · " : "") + "costo con IVA incluido"; }
    }
    return json(out);
  } catch (e) {
    return json({ error: String((e as Error).message ?? e) }, 500);
  }
});
