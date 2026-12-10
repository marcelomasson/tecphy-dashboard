// Cria usuários (login + senha, sem e-mail) e troca senhas. Só o administrador pode chamar.
import { createClient } from "npm:@supabase/supabase-js@2";

const DOMINIO = "pedidos.tecphy.com.br"; // e-mail interno, nunca recebe mensagens
const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const resp = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...CORS, "Content-Type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return resp({ erro: "Método não permitido" }, 405);
  try {
    const adm = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
      auth: { persistSession: false, autoRefreshToken: false },
    });
    const token = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
    const { data: quem, error: eq } = await adm.auth.getUser(token);
    if (eq || !quem?.user) return resp({ erro: "Sessão inválida" }, 401);
    const { data: eu } = await adm.from("perfis").select("papel, ativo").eq("id", quem.user.id).single();
    if (!eu || eu.papel !== "admin" || !eu.ativo) return resp({ erro: "Só o administrador pode fazer isso" }, 403);

    const b = await req.json();
    const senhaOk = (s: unknown) => typeof s === "string" && s.length >= 6;

    if (b.acao === "criar") {
      const usuario = String(b.usuario || "").trim().toLowerCase();
      const nome = String(b.nome || "").trim();
      if (!/^[a-z0-9._-]{3,30}$/.test(usuario)) return resp({ erro: "Usuário: 3 a 30 letras/números, sem espaço nem acento (pode usar . _ -)" }, 400);
      if (!nome) return resp({ erro: "Informe o nome" }, 400);
      if (!senhaOk(b.senha)) return resp({ erro: "A senha precisa ter pelo menos 6 caracteres" }, 400);
      const { data: existe } = await adm.from("perfis").select("id").ilike("usuario", usuario).maybeSingle();
      if (existe) return resp({ erro: "Esse usuário já existe" }, 409);
      const { data: novo, error } = await adm.auth.admin.createUser({
        email: `${usuario}@${DOMINIO}`, password: b.senha, email_confirm: true, user_metadata: { nome, usuario },
      });
      if (error || !novo?.user) return resp({ erro: error?.message || "Falha ao criar" }, 400);
      const papeis = ["admin", "staff", "vendedor", "representante", "distribuidor", "pendente"];
      const campos: Record<string, unknown> = { nome, usuario, papel: papeis.includes(b.papel) ? b.papel : "vendedor" };
      for (const k of ["vendedor_probus", "pct_representante", "modo_pct", "desconto_max", "cliente_id", "ver_custos"]) {
        if (b[k] !== undefined && b[k] !== "") campos[k] = b[k];
      }
      const { error: ep } = await adm.from("perfis").update(campos).eq("id", novo.user.id);
      if (ep) return resp({ erro: "Usuário criado, mas houve erro no perfil: " + ep.message, id: novo.user.id }, 207);
      return resp({ ok: true, id: novo.user.id });
    }

    if (b.acao === "senha") {
      if (!b.id) return resp({ erro: "Usuário não informado" }, 400);
      if (!senhaOk(b.senha)) return resp({ erro: "A senha precisa ter pelo menos 6 caracteres" }, 400);
      const { error } = await adm.auth.admin.updateUserById(b.id, { password: b.senha });
      if (error) return resp({ erro: error.message }, 400);
      return resp({ ok: true });
    }

    return resp({ erro: "Ação desconhecida" }, 400);
  } catch (e) {
    return resp({ erro: String((e as Error)?.message || e) }, 500);
  }
});
