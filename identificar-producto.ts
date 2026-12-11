// Supabase Edge Function: identificar-producto
// Recibe la foto de un producto (botella, lata, paquete, caja), lo reconoce con Gemini
// y dice si ya existe en el inventario de la despensa, con datos para cargarlo.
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

    const { data: prods } = await sb.from("productos").select("sku,nombre,categoria,precio,envase").eq("activo", true);
    const catalogo = (prods ?? []).map((p) => `${p.sku} | ${p.nombre} | ${p.categoria} | Gs. ${p.precio}${p.envase ? " | envase " + p.envase : ""}`).join("\n");
    const cats = [...new Set((prods ?? []).map((p) => p.categoria))].join(", ");

    const prompt = `Sos el asistente de inventario de una despensa en Paraguay (bebidas, cervezas, gaseosas, helados, comestibles).
Mirá la foto: muestra un producto (o varias unidades / un paquete / una caja de un mismo producto). Reconocelo por la marca, la variedad y el tamaño que se leen en la etiqueta.
Devolvé SOLO un JSON con esta forma:
{"reconocido": boolean, "nombre": string, "marca": string|null, "variedad": string|null, "contenido": string|null, "envase_tipo": "lata"|"botella vidrio"|"botella plástico"|"caja"|"paquete"|"vaso"|"otro"|null,
 "categoria": string, "retornable": "chica"|"grande"|null, "codigo_barras": string|null, "unidades": number, "explicacion_unidades": string|null,
 "sku": string|null, "alternativas": string[], "sku_sugerido": string, "confianza": "alta"|"media"|"baja", "nota": string|null}
Reglas:
- "nombre": nombre corto como los del catálogo (ej.: "Pilsen lata 269 ml", "Coca Cola 2 L", "Brahma Chopp 940 ml"): marca + variedad si no es la común + envase si importa + contenido.
- "sku": el código del catálogo que es EXACTAMENTE este producto (misma marca, variedad y tamaño). Si hay duda entre dos, poné el más probable y el otro en "alternativas". Si no está en el catálogo, null. No inventes códigos.
- "alternativas": hasta 3 códigos del catálogo parecidos (otro tamaño o variedad de la misma marca).
- "sku_sugerido": si no está en el catálogo, un código nuevo con el estilo de los existentes (ej.: "LAT-PIL-269", "GAS-COC-2L"), en mayúsculas.
- "categoria": preferí una de estas categorías existentes: ${cats || "(ninguna aún)"}. Solo si ninguna sirve, proponé una nueva corta.
- "retornable": "chica" si es una botella de vidrio retornable de cerveza de hasta 400 ml, "grande" si es una botella de vidrio retornable de cerveza de más de 400 ml; null en latas, plásticos y lo demás.
- "unidades": cuántas unidades sueltas se ven o contiene el paquete/caja (ej.: pack de 6 = 6, caja de 12 = 12, una sola lata = 1). Si es un paquete cerrado y el número figura impreso, usalo. Explicá en "explicacion_unidades" cómo lo contaste.
- "codigo_barras": los dígitos del código de barras solo si se leen completos y con claridad; si no, null.
- Si la foto no muestra un producto reconocible, "reconocido": false y explicá en "nota" qué foto conviene sacar.
Catálogo de la despensa (código | nombre | categoría | precio de venta | envase):
${catalogo || "(vacío)"}`;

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
    let out: any;
    try { out = JSON.parse(txt.replace(/^```json\s*|\s*```$/g, "")); } catch { return json({ error: "No se pudo reconocer el producto. Probá con otra foto, de frente a la etiqueta." }, 422); }
    // Solo se aceptan códigos que existen de verdad en el catálogo.
    const skus = new Set((prods ?? []).map((p) => String(p.sku).toUpperCase()));
    out.sku = out.sku && skus.has(String(out.sku).toUpperCase()) ? String(out.sku).toUpperCase() : null;
    out.alternativas = (Array.isArray(out.alternativas) ? out.alternativas : []).map((x: unknown) => String(x).toUpperCase()).filter((x: string) => skus.has(x) && x !== out.sku).slice(0, 3);
    let sug = String(out.sku_sugerido || "NUEVO").toUpperCase().replace(/[^A-Z0-9-]/g, "").slice(0, 26) || "NUEVO", n = 2;
    const base = sug; while (skus.has(sug)) sug = `${base}-${n++}`;
    out.sku_sugerido = sug;
    out.unidades = Math.max(1, Math.min(500, Math.round(Number(out.unidades) || 1)));
    return json(out);
  } catch (e) {
    return json({ error: String((e as Error).message ?? e) }, 500);
  }
});
