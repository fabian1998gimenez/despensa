// Supabase Edge Function: foto-producto
// El administrador indica la dirección de una imagen; la función la descarga,
// la guarda en el almacenamiento propio (bucket "productos") y la asigna al producto.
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
    const url = Deno.env.get("SUPABASE_URL")!;
    const user = createClient(url, (Deno.env.get("SUPABASE_ANON_KEY") ?? Deno.env.get("SUPABASE_PUBLISHABLE_KEY"))!, {
      global: { headers: { Authorization: req.headers.get("Authorization") ?? "" } },
    });
    const { data: esAdmin } = await user.rpc("es_admin");
    if (!esAdmin) return json({ error: "Solo el administrador puede cambiar fotos." }, 401);

    const { pid, origen } = await req.json();
    if (!pid || !/^https:\/\//.test(origen ?? "")) return json({ error: "Faltan datos o la dirección no es https." }, 400);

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
    return json({ url: pub });
  } catch (e) {
    return json({ error: String((e as Error).message ?? e) }, 500);
  }
});
