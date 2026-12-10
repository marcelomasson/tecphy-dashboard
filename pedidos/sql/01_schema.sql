-- ================= App de Pedidos Tecphy =================
create extension if not exists pgcrypto;

-- ---------- perfis (um por usuário do Auth) ----------
create table public.perfis (
  id uuid primary key references auth.users(id) on delete cascade,
  email text not null,
  nome text,
  papel text not null default 'pendente' check (papel in ('pendente','admin','staff','vendedor','representante','distribuidor')),
  ativo boolean not null default true,
  vendedor_probus text,                     -- nome do vendedor como aparece no Probus (liga a carteira)
  pct_representante numeric(6,4) not null default 0,  -- ex.: 0.05 = 5%
  modo_pct text not null default 'embutido' check (modo_pct in ('acrescimo','embutido')),
  desconto_max numeric(6,4) not null default 0.05,     -- desconto que passa sem aprovação
  cliente_id bigint,                         -- conta própria do distribuidor/cliente direto
  ver_custos boolean not null default false, -- staff: pode ver custo e margem
  criado_em timestamptz not null default now()
);

-- ---------- clientes ----------
create table public.clientes (
  id bigserial primary key,
  codigo_probus text unique,
  nome text not null,
  vendedor_probus text,
  vendedor_id uuid references public.perfis(id) on delete set null,
  tabela text not null default 'padrao' check (tabela in ('padrao','distribuidor')),
  cidade text, uf text, cnpj text,
  ativo boolean not null default true,
  criado_em timestamptz not null default now()
);
alter table public.perfis add constraint perfis_cliente_fk foreign key (cliente_id) references public.clientes(id) on delete set null;

-- ---------- produtos e preços ----------
create table public.produtos (
  id bigserial primary key,
  codigo text unique not null,
  nome text not null,
  outros_codigos text,
  linha text,
  unidade text not null default 'KG',
  preco_padrao numeric(12,4),
  preco_distribuidor numeric(12,4),
  preco_minimo numeric(12,4),
  ativo boolean not null default true,
  atualizado_em timestamptz not null default now()
);
-- custo separado: só admin e staff autorizado enxergam
create table public.produtos_custos (
  produto_id bigint primary key references public.produtos(id) on delete cascade,
  custo numeric(12,4),
  origem text,
  atualizado_em timestamptz not null default now()
);

-- ---------- pedidos ----------
create sequence public.pedido_numero_seq start 1;
create table public.pedidos (
  id uuid primary key default gen_random_uuid(),
  numero int not null unique default nextval('public.pedido_numero_seq'),
  cliente_id bigint not null references public.clientes(id),
  criado_por uuid not null references public.perfis(id),
  vendedor_nome text, cliente_nome text, cliente_codigo text,
  status text not null default 'enviado' check (status in ('enviado','aguardando_aprovacao','aprovado','reprovado','lancado_probus','faturado','cancelado')),
  motivo_aprovacao text,
  cond_pagamento text, frete text, previsao_entrega date, observacao text,
  total numeric(14,2) not null default 0,
  comissao_pct numeric(6,4) not null default 0,
  comissao_valor numeric(14,2) not null default 0,
  analisado_por uuid references public.perfis(id),
  analisado_em timestamptz,
  comentario_staff text,
  criado_em timestamptz not null default now()
);
create table public.pedido_itens (
  id bigserial primary key,
  pedido_id uuid not null references public.pedidos(id) on delete cascade,
  produto_id bigint not null references public.produtos(id),
  codigo text, nome text,
  quantidade numeric(14,3) not null check (quantidade > 0),
  preco_tabela numeric(12,4) not null,
  preco_unit numeric(12,4) not null,
  desconto_pct numeric(8,4) not null default 0,
  subtotal numeric(14,2) not null,
  abaixo_minimo boolean not null default false
);
create table public.pedido_eventos (
  id bigserial primary key,
  pedido_id uuid not null references public.pedidos(id) on delete cascade,
  usuario uuid references public.perfis(id),
  status text, comentario text,
  criado_em timestamptz not null default now()
);
create index on public.clientes(vendedor_id);
create index on public.pedidos(criado_por);
create index on public.pedidos(cliente_id);
create index on public.pedidos(status);
create index on public.pedido_itens(pedido_id);
create index on public.pedido_eventos(pedido_id);

-- ---------- funções auxiliares (sem recursão de RLS) ----------
create or replace function public.meu_papel() returns text language sql stable security definer set search_path = public as $$
  select papel from public.perfis where id = auth.uid() and ativo
$$;
create or replace function public.e_interno() returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select papel in ('admin','staff') from public.perfis where id = auth.uid() and ativo), false)
$$;
create or replace function public.e_admin() returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select papel = 'admin' from public.perfis where id = auth.uid() and ativo), false)
$$;
create or replace function public.ve_custos() returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select papel = 'admin' or (papel = 'staff' and ver_custos) from public.perfis where id = auth.uid() and ativo), false)
$$;
create or replace function public.pode_ver_cliente(c bigint) returns boolean language sql stable security definer set search_path = public as $$
  select public.e_interno()
      or exists (select 1 from public.clientes cl join public.perfis p on p.id = auth.uid() and p.ativo
                 where cl.id = c and cl.ativo and (
                   (p.papel in ('vendedor','representante') and cl.vendedor_id = p.id) or
                   (p.papel = 'distribuidor' and p.cliente_id = cl.id)))
$$;

-- novo usuário do Auth -> perfil; o primeiro vira admin, os demais aguardam liberação
create or replace function public.novo_usuario() returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.perfis (id, email, nome, papel)
  values (new.id, new.email, coalesce(new.raw_user_meta_data->>'nome', split_part(new.email,'@',1)),
          case when exists (select 1 from public.perfis where papel = 'admin') then 'pendente' else 'admin' end);
  return new;
end $$;
create trigger on_auth_user_created after insert on auth.users for each row execute function public.novo_usuario();

-- ao associar vendedor_probus a um perfil, a carteira (clientes com esse vendedor no Probus) passa a ser dele
create or replace function public.sincroniza_carteira() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.vendedor_probus is distinct from old.vendedor_probus and new.vendedor_probus is not null and new.vendedor_probus <> '' then
    update public.clientes set vendedor_id = new.id where vendedor_probus = new.vendedor_probus and vendedor_id is null;
  end if;
  return new;
end $$;
create trigger perfis_carteira after update of vendedor_probus on public.perfis for each row execute function public.sincroniza_carteira();

-- ---------- RLS ----------
alter table public.perfis enable row level security;
alter table public.clientes enable row level security;
alter table public.produtos enable row level security;
alter table public.produtos_custos enable row level security;
alter table public.pedidos enable row level security;
alter table public.pedido_itens enable row level security;
alter table public.pedido_eventos enable row level security;

create policy perfis_le on public.perfis for select to authenticated using (id = auth.uid() or public.e_interno());
create policy perfis_admin on public.perfis for update to authenticated using (public.e_admin()) with check (public.e_admin());

create policy clientes_le on public.clientes for select to authenticated using (public.pode_ver_cliente(id));
create policy clientes_admin_ins on public.clientes for insert to authenticated with check (public.e_admin());
create policy clientes_admin_upd on public.clientes for update to authenticated using (public.e_admin()) with check (public.e_admin());

create policy produtos_le on public.produtos for select to authenticated using (public.meu_papel() is not null and public.meu_papel() <> 'pendente' and (ativo or public.e_interno()));
create policy produtos_admin_ins on public.produtos for insert to authenticated with check (public.e_admin());
create policy produtos_admin_upd on public.produtos for update to authenticated using (public.e_admin()) with check (public.e_admin());

create policy custos_le on public.produtos_custos for select to authenticated using (public.ve_custos());
create policy custos_admin_ins on public.produtos_custos for insert to authenticated with check (public.e_admin());
create policy custos_admin_upd on public.produtos_custos for update to authenticated using (public.e_admin()) with check (public.e_admin());

create policy pedidos_le on public.pedidos for select to authenticated using (public.e_interno() or criado_por = auth.uid() or public.pode_ver_cliente(cliente_id));
create policy itens_le on public.pedido_itens for select to authenticated using (exists (select 1 from public.pedidos p where p.id = pedido_id));
create policy eventos_le on public.pedido_eventos for select to authenticated using (exists (select 1 from public.pedidos p where p.id = pedido_id));
-- pedidos só são criados/alterados pelas funções abaixo (sem insert/update direto)

-- ---------- preço de tabela para o usuário atual ----------
create or replace function public.preco_tabela(p_produto bigint, p_cliente bigint) returns numeric language plpgsql stable security definer set search_path = public as $$
declare pr record; cl record; me record; base numeric;
begin
  select * into me from public.perfis where id = auth.uid() and ativo;
  select * into pr from public.produtos where id = p_produto;
  select * into cl from public.clientes where id = p_cliente;
  if me is null or pr is null then return null; end if;
  if me.papel = 'distribuidor' or cl.tabela = 'distribuidor' then base := coalesce(pr.preco_distribuidor, pr.preco_padrao);
  else base := pr.preco_padrao; end if;
  if me.papel = 'representante' and me.modo_pct = 'acrescimo' then base := base * (1 + me.pct_representante); end if;
  return round(base, 4);
end $$;

-- tabela de preços do usuário para um cliente (usado na tela do pedido)
create or replace function public.minha_tabela(p_cliente bigint)
returns table(produto_id bigint, codigo text, nome text, linha text, unidade text, preco numeric, preco_minimo_cliente numeric)
language sql stable security definer set search_path = public as $$
  select p.id, p.codigo, p.nome, p.linha, p.unidade, public.preco_tabela(p.id, p_cliente),
         case when public.e_interno() then p.preco_minimo else null end
  from public.produtos p
  where p.ativo and public.pode_ver_cliente(p_cliente) and p.preco_padrao is not null
  order by p.nome
$$;

-- ---------- criar pedido (valida tudo no servidor) ----------
create or replace function public.criar_pedido(p_cliente bigint, p_itens jsonb, p_cond_pagamento text, p_frete text, p_previsao date, p_observacao text)
returns uuid language plpgsql security definer set search_path = public as $$
declare me record; ped uuid; it jsonb; pr record; tab numeric; unit numeric; desc_pct numeric; precisa boolean := false; motivos text[] := '{}';
        tot numeric := 0; qtd numeric; abaixo boolean;
begin
  select * into me from public.perfis where id = auth.uid() and ativo;
  if me is null or me.papel = 'pendente' then raise exception 'Usuário sem acesso liberado'; end if;
  if not public.pode_ver_cliente(p_cliente) then raise exception 'Cliente fora da sua carteira'; end if;
  if jsonb_array_length(coalesce(p_itens,'[]'::jsonb)) = 0 then raise exception 'Pedido sem itens'; end if;
  insert into public.pedidos (cliente_id, criado_por, vendedor_nome, cliente_nome, cliente_codigo, cond_pagamento, frete, previsao_entrega, observacao, comissao_pct)
  select p_cliente, me.id, coalesce(me.nome, me.email), c.nome, c.codigo_probus, p_cond_pagamento, p_frete, p_previsao, p_observacao,
          case when me.papel = 'representante' then me.pct_representante else 0 end
  from public.clientes c where c.id = p_cliente
  returning id into ped;
  for it in select * from jsonb_array_elements(p_itens) loop
    select * into pr from public.produtos where id = (it->>'produto_id')::bigint and ativo;
    if pr is null then raise exception 'Produto inválido'; end if;
    qtd := (it->>'quantidade')::numeric;
    if qtd is null or qtd <= 0 then raise exception 'Quantidade inválida para %', pr.nome; end if;
    tab := public.preco_tabela(pr.id, p_cliente);
    if tab is null then raise exception 'Produto % sem preço de tabela', pr.nome; end if;
    unit := coalesce((it->>'preco_unit')::numeric, tab);
    if me.papel = 'distribuidor' then unit := tab; end if;   -- distribuidor não altera preço
    desc_pct := case when tab > 0 then 1 - unit / tab else 0 end;
    abaixo := pr.preco_minimo is not null and unit < pr.preco_minimo;
    if desc_pct > me.desconto_max + 0.00005 then precisa := true; motivos := motivos || format('%s: desconto de %s%% (limite %s%%)', pr.nome, round(desc_pct*100,1), round(me.desconto_max*100,1)); end if;
    if abaixo then precisa := true; motivos := motivos || format('%s: abaixo do preço mínimo', pr.nome); end if;
    insert into public.pedido_itens (pedido_id, produto_id, codigo, nome, quantidade, preco_tabela, preco_unit, desconto_pct, subtotal, abaixo_minimo)
    values (ped, pr.id, pr.codigo, pr.nome, qtd, tab, unit, desc_pct, round(qtd*unit, 2), abaixo);
    tot := tot + round(qtd*unit, 2);
  end loop;
  update public.pedidos set total = tot,
         comissao_valor = round(tot * comissao_pct, 2),
         status = case when precisa then 'aguardando_aprovacao' else 'enviado' end,
         motivo_aprovacao = case when precisa then array_to_string(motivos, '; ') else null end
   where id = ped;
  insert into public.pedido_eventos (pedido_id, usuario, status, comentario)
  values (ped, me.id, case when precisa then 'aguardando_aprovacao' else 'enviado' end, 'Pedido criado');
  return ped;
end $$;

-- ---------- staff muda status ----------
create or replace function public.mudar_status(p_pedido uuid, p_status text, p_comentario text) returns void
language plpgsql security definer set search_path = public as $$
declare me record; atual text;
begin
  select * into me from public.perfis where id = auth.uid() and ativo;
  select status into atual from public.pedidos where id = p_pedido;
  if atual is null then raise exception 'Pedido não encontrado'; end if;
  if p_status = 'cancelado' and exists (select 1 from public.pedidos where id = p_pedido and criado_por = me.id) and atual in ('enviado','aguardando_aprovacao') then
    null; -- quem criou pode cancelar antes da análise
  elsif not public.e_interno() then raise exception 'Sem permissão';
  end if;
  if p_status not in ('enviado','aguardando_aprovacao','aprovado','reprovado','lancado_probus','faturado','cancelado') then raise exception 'Status inválido'; end if;
  update public.pedidos set status = p_status, analisado_por = me.id, analisado_em = now(),
         comentario_staff = coalesce(p_comentario, comentario_staff) where id = p_pedido;
  insert into public.pedido_eventos (pedido_id, usuario, status, comentario) values (p_pedido, me.id, p_status, p_comentario);
end $$;

grant execute on function public.criar_pedido(bigint, jsonb, text, text, date, text) to authenticated;
grant execute on function public.mudar_status(uuid, text, text) to authenticated;
grant execute on function public.minha_tabela(bigint) to authenticated;
revoke execute on function public.criar_pedido(bigint, jsonb, text, text, date, text) from anon, public;
revoke execute on function public.mudar_status(uuid, text, text) from anon, public;
revoke execute on function public.minha_tabela(bigint) from anon, public;

revoke execute on function public.preco_tabela(bigint, bigint) from anon, public;
grant execute on function public.preco_tabela(bigint, bigint) to authenticated;
