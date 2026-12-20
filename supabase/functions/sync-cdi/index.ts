// Edge Function: sync-cdi
// Busca o CDI diário (SGS 12 / Banco Central) e grava em financas.cdi_diario via
// RPC financas.upsert_cdi (executável apenas por service_role).
//
// Agendamento sugerido (pg_cron, dias úteis às 09:15 BRT):
//   select cron.schedule('sync-cdi', '15 12 * * 1-5',
//     $$ select net.http_post(url := '<SUPABASE_URL>/functions/v1/sync-cdi',
//        headers := jsonb_build_object('x-sync-secret', '<SYNC_CDI_SECRET>')) $$);
//
// Segurança: a função só roda com o cabeçalho x-sync-secret igual ao segredo
// SYNC_CDI_SECRET (supabase secrets set SYNC_CDI_SECRET=...). A anon key sozinha
// não basta. Deploy com --no-verify-jwt, porque quem autentica é o segredo.
//
// Parâmetros opcionais (query string): ?desde=AAAA-MM-DD  (carga histórica)
// A API SGS exige dataInicial/dataFinal para séries diárias e limita a janela;
// usamos janelas de no máximo 365 dias.
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const SGS = "https://api.bcb.gov.br/dados/serie/bcdata.sgs.12/dados";
const fmt = (d: Date) =>
  `${String(d.getUTCDate()).padStart(2, "0")}/${String(d.getUTCMonth() + 1).padStart(2, "0")}/${d.getUTCFullYear()}`;

type PontoSGS = { data: string; valor: string };

async function buscarJanela(ini: Date, fim: Date, tentativas = 3): Promise<PontoSGS[]> {
  const url = `${SGS}?formato=json&dataInicial=${fmt(ini)}&dataFinal=${fmt(fim)}`;
  for (let i = 1; i <= tentativas; i++) {
    try {
      const r = await fetch(url, { headers: { Accept: "application/json" }, signal: AbortSignal.timeout(20_000) });
      if (r.status === 404) return []; // sem dados na janela (feriados/fins de semana)
      if (!r.ok) throw new Error(`SGS HTTP ${r.status}`);
      const j = await r.json();
      if (!Array.isArray(j)) throw new Error("Resposta SGS inesperada");
      return j.filter((p) => typeof p?.data === "string" && typeof p?.valor === "string");
    } catch (e) {
      if (i === tentativas) throw e;
      await new Promise((res) => setTimeout(res, 1000 * 2 ** i)); // backoff 2s, 4s
    }
  }
  return [];
}

function segredoConfere(recebido: string | null): boolean {
  const esperado = Deno.env.get("SYNC_CDI_SECRET") ?? "";
  if (!esperado || !recebido || recebido.length !== esperado.length) return false;
  let diff = 0; // comparação em tempo constante
  for (let i = 0; i < esperado.length; i++) diff |= esperado.charCodeAt(i) ^ recebido.charCodeAt(i);
  return diff === 0;
}

Deno.serve(async (req) => {
  if (!segredoConfere(req.headers.get("x-sync-secret"))) {
    return new Response(JSON.stringify({ ok: false, erro: "não autorizado" }), {
      status: 401, headers: { "Content-Type": "application/json" },
    });
  }
  try {
    const supabase = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
      db: { schema: "financas" },
    });
    const qs = new URL(req.url).searchParams;
    let ini: Date;
    if (qs.get("desde")) {
      if (!/^\d{4}-\d{2}-\d{2}$/.test(qs.get("desde")!)) {
        return new Response(JSON.stringify({ ok: false, erro: "desde deve ser AAAA-MM-DD" }), { status: 400 });
      }
      ini = new Date(qs.get("desde")! + "T00:00:00Z");
    } else {
      const { data } = await supabase.from("cdi_diario").select("data").order("data", { ascending: false }).limit(1);
      ini = data?.[0]?.data ? new Date(data[0].data + "T00:00:00Z") : new Date(Date.UTC(new Date().getUTCFullYear() - 2, 0, 1));
      ini.setUTCDate(ini.getUTCDate() - 5); // re-sincroniza a última semana (retificações)
    }
    const hoje = new Date();
    let total = 0;
    for (let a = new Date(ini); a <= hoje; ) {
      const b = new Date(a); b.setUTCDate(b.getUTCDate() + 364);
      const fim = b > hoje ? hoje : b;
      const serie = await buscarJanela(a, fim);
      if (serie.length) {
        const { data, error } = await supabase.rpc("upsert_cdi", { p_serie: serie });
        if (error) throw error;
        total += data as number;
      }
      a = new Date(fim); a.setUTCDate(a.getUTCDate() + 1);
    }
    return Response.json({ ok: true, gravados: total, desde: ini.toISOString().slice(0, 10) });
  } catch (e) {
    return Response.json({ ok: false, erro: String(e) }, { status: 502 });
  }
});
