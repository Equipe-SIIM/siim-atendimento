import { createClient } from "npm:@supabase/supabase-js@2.49.8";

const origin = "https://equipe-siim.github.io";
const headers = {
  "Access-Control-Allow-Origin": origin,
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Content-Type": "application/json",
  "Cache-Control": "no-store",
};
const reply = (state: string, status = 200) =>
  new Response(JSON.stringify({ state }), { status, headers });

Deno.serve(async (req) => {
  if (req.headers.get("origin") && req.headers.get("origin") !== origin) return reply("ORIGEM_INVALIDA", 403);
  if (req.method === "OPTIONS") return new Response(null, { headers });
  if (req.method !== "POST") return reply("METODO_INVALIDO", 405);
  const token = req.headers.get("authorization")?.match(/^Bearer (.+)$/i)?.[1];
  if (!token) return reply("SEM_SESSAO", 401);
  const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
    { auth: { persistSession: false, autoRefreshToken: false } });
  const { data: { user }, error } = await db.auth.getUser(token);
  if (error || !user) return reply("SEM_SESSAO", 401);
  const input = await req.json().catch(() => null);
  const uuid = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i;
  if (!input || !uuid.test(input.chat) || !uuid.test(input.request) ||
      typeof input.body !== "string" || !input.body.trim() || input.body.length > 4096)
    return reply("TEXTO_INVALIDO", 400);
  const { data: profile, error: profileError } = await db.from("siim_profiles")
    .select("display_name").eq("user_id", user.id).eq("active", true).maybeSingle();
  if (profileError) return reply("PERFIL_INDISPONIVEL", 503);
  const firstName = profile?.display_name?.trim().split(/\s+/u)[0];
  if (!firstName) return reply("NOME_DO_ATENDENTE_AUSENTE", 409);
  const name = firstName === firstName.toLocaleUpperCase("pt-BR")
    ? firstName[0] + firstName.slice(1).toLocaleLowerCase("pt-BR")
    : firstName;
  const signedBody = name + ":\n" + input.body.trim();
  if (signedBody.length > 4096) return reply("TEXTO_INVALIDO", 400);
  const { data: reservation, error: refused } = await db.rpc("siim_wa_reserve", {
    p_actor: user.id, p_chat: input.chat, p_request: input.request, p_body: signedBody,
  });
  if (refused) {
    const known = ["SEM_PERMISSAO","JANELA_ENCERRADA","LIMITE_DE_ENVIO","ENVIO_JA_REGISTRADO","REQUISICAO_INVALIDA"];
    return reply(known.includes(refused.message) ? refused.message : "RESERVA_INDISPONIVEL", 409);
  }
  if (reservation.state !== "NOVO") return reply(reservation.state);
  let state = "INCERTO";
  let meta = null;
  try {
    const response = await fetch("https://graph.facebook.com/v25.0/" + reservation.phone_id + "/messages", {
      method: "POST", signal: AbortSignal.timeout(12000),
      headers: { Authorization: "Bearer " + reservation.token, "Content-Type": "application/json" },
      body: JSON.stringify({ messaging_product: "whatsapp", to: reservation.to, type: "text",
        text: { body: signedBody, preview_url: false } }),
    });
    const data = await response.json();
    if (response.ok && typeof data.messages?.[0]?.id === "string" && data.messages[0].id.startsWith("wamid.")) {
      state = "ACEITO";
      meta = data.messages[0].id;
    } else if (response.status >= 400 && response.status < 500 && data.error) state = "RECUSADO";
  } catch { /* An ambiguous response must never trigger another dispatch. */ }
  const saved = await db.rpc("siim_wa_finish",{p_request:input.request,p_state:state,p_meta:meta});
  return reply(saved.error ? "INCERTO" : state);
});
