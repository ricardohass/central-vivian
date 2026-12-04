-- Cronograma de pagamentos de cada venda.
-- venda_pagamentos: uma linha por pagamento combinado (data, forma, valor) com status recebido/pendente.
-- A venda nova já nasce com o cronograma (o formulário manda; sem ele, monta pelo jeito de pagar).
-- A rotina da Berry, antes de achar que um pagamento é venda nova, procura no cronograma da pessoa
-- um pagamento pendente com o mesmo valor (ou a soma das próximas parcelas pendentes) e dá baixa;
-- se for parcela de venda antiga sem cronograma, acrescenta o pagamento como recebido nessa venda.
-- Vendas antigas recebem o cronograma montado pelos dados de pagamento que já tinham.
-- Pode rodar mais de uma vez.

create table if not exists public.venda_pagamentos (
  id uuid primary key default gen_random_uuid(),
  venda_id uuid not null references public.vendas(id) on delete cascade,
  vencimento date not null,
  valor numeric(12,2) not null check (valor > 0),
  forma text not null check (forma in ('pix','cartao','boleto')),
  status text not null default 'pendente' check (status in ('pendente','recebido')),
  recebido_em date,
  berry_tx text,
  obs text,
  created_at timestamptz not null default now(),
  updated_at timestamptz,
  updated_by text
);
create index if not exists venda_pagamentos_venda_idx on public.venda_pagamentos (venda_id, vencimento);
alter table public.venda_pagamentos enable row level security;
revoke all on public.venda_pagamentos from anon, authenticated;

-- mesma pessoa: e-mail, CPF/CNPJ ou final do telefone
create or replace function public.pessoa_bate(p_email text, p_doc text, p_tel text, p_emails text[], p_docs text[], p_tels text[])
returns boolean
language sql
immutable
as $$
  select lower(trim(coalesce(p_email, ''))) = any(coalesce(p_emails, '{}'))
      or nullif(regexp_replace(coalesce(p_doc, ''), '\D', '', 'g'), '') = any(coalesce(p_docs, '{}'))
      or (length(regexp_replace(coalesce(p_tel, ''), '\D', '', 'g')) >= 8
          and right(regexp_replace(p_tel, '\D', '', 'g'), 8) = any(coalesce(p_tels, '{}')))
$$;

-- nome do produto na Berry → produtos da Central (mesma leitura da rotina ao registrar acessos)
create or replace function public.rotina_produtos_chaves(p_nome text)
returns text[]
language sql
immutable
as $$
  select case
    when p_nome ~* 'black' and p_nome ~* 'renova' then array['mentoria','posgrad']
    when p_nome ~* 'mentoria' and p_nome ~* 'p[oó]s' then array['mentoria','posgrad']
    when p_nome ~* 'master legacy' and p_nome ~* 'mentoria' then array['master','mentoria']
    when p_nome ~* 'master legacy' then array['master']
    when p_nome ~* 'mentoria' then array['mentoria']
    when p_nome ~* 'p[oó]s' then array['posgrad']
    when p_nome ~* 'workshop' then array['workshop']
    when p_nome ~* 'thunder' then array['thunder']
    else array['outro'] end
$$;

-- Grava o cronograma da venda: o que não veio na lista sai, o que tem id é atualizado, o resto entra.
create or replace function public.venda_pagamentos_salvar(p_venda_id uuid, p_pag jsonb, p_quem text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  x jsonb;
  v_id uuid;
  v_st text;
begin
  if p_pag is null or jsonb_typeof(p_pag) <> 'array' then return; end if;
  if jsonb_array_length(p_pag) > 60 then raise exception 'pagamentos demais no cronograma'; end if;

  delete from public.venda_pagamentos
  where venda_id = p_venda_id
    and id not in (select (e->>'id')::uuid from jsonb_array_elements(p_pag) e where coalesce(e->>'id', '') <> '');

  for x in select value from jsonb_array_elements(p_pag) loop
    if nullif(x->>'vencimento', '') is null then raise exception 'cronograma: informe a data de cada pagamento'; end if;
    if coalesce((x->>'valor')::numeric, 0) <= 0 then raise exception 'cronograma: informe o valor de cada pagamento'; end if;
    if coalesce(x->>'forma', '') not in ('pix','cartao','boleto') then raise exception 'cronograma: forma de pagamento inválida'; end if;
    v_st := coalesce(nullif(x->>'status', ''), 'pendente');
    if v_st not in ('pendente','recebido') then raise exception 'cronograma: status inválido'; end if;
    v_id := nullif(x->>'id', '')::uuid;

    if v_id is not null and exists (select 1 from public.venda_pagamentos where id = v_id and venda_id = p_venda_id) then
      update public.venda_pagamentos set
        vencimento = (x->>'vencimento')::date,
        valor = (x->>'valor')::numeric,
        forma = x->>'forma',
        status = v_st,
        recebido_em = case when v_st = 'recebido' then coalesce(recebido_em, nullif(x->>'recebido_em', '')::date, (x->>'vencimento')::date) end,
        obs = left(nullif(trim(x->>'obs'), ''), 300),
        updated_at = now(), updated_by = p_quem
      where id = v_id;
    else
      insert into public.venda_pagamentos (venda_id, vencimento, valor, forma, status, recebido_em, berry_tx, obs, updated_by)
      values (p_venda_id, (x->>'vencimento')::date, (x->>'valor')::numeric, x->>'forma', v_st,
              case when v_st = 'recebido' then coalesce(nullif(x->>'recebido_em', '')::date, (x->>'vencimento')::date) end,
              nullif(x->>'berry_tx', ''), left(nullif(trim(x->>'obs'), ''), 300), p_quem);
    end if;
  end loop;
end;
$$;
revoke all on function public.venda_pagamentos_salvar(uuid, jsonb, text) from public, anon, authenticated;

-- Cronograma montado pelo jeito de pagar registrado na venda (para quem não mandou o cronograma).
-- PIX/cartão: um pagamento recebido no dia da venda. Recorrente: entrada recebida + parcelas mensais pendentes.
create or replace function public.venda_pagamentos_padrao(p_venda_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v public.vendas;
  r jsonb := '[]';
  f text;
  i int;
begin
  select * into v from public.vendas where id = p_venda_id;
  if not found or v.valor_total is null then return r; end if;
  if v.forma_pagamento like '%_recorrente' and v.parcelas_qtd is not null and v.parcela_valor is not null then
    f := case v.forma_pagamento when 'pix_recorrente' then 'pix' when 'boleto_recorrente' then 'boleto' else 'cartao' end;
    if coalesce(v.entrada_valor, 0) > 0 then
      r := r || jsonb_build_object('vencimento', v.data_venda, 'valor', v.entrada_valor,
                                   'forma', coalesce(v.entrada_forma, f), 'status', 'recebido');
    end if;
    for i in 0 .. v.parcelas_qtd - 1 loop
      r := r || jsonb_build_object('vencimento', (coalesce(v.primeiro_vencimento, v.data_venda) + make_interval(months => i))::date,
                                   'valor', v.parcela_valor, 'forma', f, 'status', 'pendente');
    end loop;
  else
    r := jsonb_build_array(jsonb_build_object('vencimento', v.data_venda, 'valor', v.valor_total,
           'forma', case when v.forma_pagamento = 'cartao' then 'cartao' else 'pix' end, 'status', 'recebido',
           'berry_tx', case when v.import_ref like 'berry:%' then substr(v.import_ref, 7) end));
  end if;
  return r;
end;
$$;
revoke all on function public.venda_pagamentos_padrao(uuid) from public, anon, authenticated;

-- Dá baixa num pagamento da Berry no cronograma da pessoa: o próximo pagamento pendente de uma venda dela
-- com o mesmo valor, ou a soma das próximas parcelas pendentes (ex.: pagou 2 parcelas de uma vez).
-- Tolerância: R$ 5 ou 1% do valor. Só pendentes com vencimento até 120 dias antes ou 90 depois do pagamento.
create or replace function public.pagamento_conciliar(p_emails text[], p_docs text[], p_tels text[], p_ids text[],
                                                      p_total_cent bigint, p_dia date, p_aplicar boolean)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  vd record;
  pg record;
  v_soma numeric;
  v_ids uuid[];
  v_tol numeric := greatest(5, p_total_cent / 100.0 * 0.01);
begin
  for vd in
    select v.id, v.aluno_nome, v.data_venda, v.vendedor from public.vendas v
    where v.status = 'ativa' and public.pessoa_bate(v.aluno_email, v.aluno_documento, v.aluno_telefone, p_emails, p_docs, p_tels)
      and exists (select 1 from public.venda_pagamentos p where p.venda_id = v.id and p.status = 'pendente'
                  and p.vencimento between p_dia - 120 and p_dia + 90)
    order by v.data_venda desc
  loop
    v_soma := 0; v_ids := '{}';
    for pg in select p.id, p.valor from public.venda_pagamentos p
              where p.venda_id = vd.id and p.status = 'pendente' and p.vencimento >= p_dia - 120
              order by p.vencimento, p.created_at
    loop
      v_soma := v_soma + pg.valor; v_ids := v_ids || pg.id;
      if abs(v_soma - p_total_cent / 100.0) <= v_tol then
        if p_aplicar then
          update public.venda_pagamentos set status = 'recebido', recebido_em = p_dia,
            berry_tx = array_to_string(p_ids, ','), updated_at = now(), updated_by = 'Rotina Berry'
          where id = any(v_ids);
        end if;
        return jsonb_build_object('venda_id', vd.id, 'aluno', vd.aluno_nome, 'data_venda', vd.data_venda,
                                  'closer', vd.vendedor, 'parcelas', cardinality(v_ids), 'acao', 'baixa');
      end if;
      exit when v_soma > p_total_cent / 100.0 + v_tol;
    end loop;
  end loop;
  return null;
end;
$$;
revoke all on function public.pagamento_conciliar(text[], text[], text[], text[], bigint, date, boolean) from public, anon, authenticated;

-- Parcela de venda antiga que não está no cronograma: entra como recebida na venda mais recente da pessoa
-- (até 400 dias antes) que tem o mesmo produto.
create or replace function public.pagamento_anexar(p_emails text[], p_docs text[], p_tels text[], p_ids text[],
                                                   p_total_cent bigint, p_dia date, p_forma text, p_produtos text, p_aplicar boolean)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  vd record;
  v_chaves text[] := public.rotina_produtos_chaves(coalesce(p_produtos, ''));
begin
  select v.id, v.aluno_nome, v.data_venda, v.vendedor into vd from public.vendas v
  where v.status = 'ativa' and v.data_venda < p_dia and v.data_venda >= p_dia - 400
    and public.pessoa_bate(v.aluno_email, v.aluno_documento, v.aluno_telefone, p_emails, p_docs, p_tels)
    and exists (select 1 from public.venda_acessos a where a.venda_id = v.id and a.produto = any(v_chaves))
  order by v.data_venda desc limit 1;
  if vd.id is null then return null; end if;
  if p_aplicar then
    insert into public.venda_pagamentos (venda_id, vencimento, valor, forma, status, recebido_em, berry_tx, obs, updated_by)
    values (vd.id, p_dia, p_total_cent / 100.0, p_forma, 'recebido', p_dia, array_to_string(p_ids, ','),
            'Acrescentado pela rotina da Berry (pagamento fora do cronograma)', 'Rotina Berry');
  end if;
  return jsonb_build_object('venda_id', vd.id, 'aluno', vd.aluno_nome, 'data_venda', vd.data_venda,
                            'closer', vd.vendedor, 'parcelas', 1, 'acao', 'acrescentado');
end;
$$;
revoke all on function public.pagamento_anexar(text[], text[], text[], text[], bigint, date, text, text, boolean) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION public.registrar_venda(p jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_id uuid;
  a jsonb;
  v_meses int;
  v_inicio date;
  v_forma text := p->>'forma_pagamento';
  v_bonus text[];
  v_bobs jsonb;
begin
  if coalesce(trim(p->>'vendedor'),'') = '' then raise exception 'vendedor obrigatório'; end if;
  if coalesce(trim(p->>'aluno_nome'),'') = '' then raise exception 'nome obrigatório'; end if;
  if coalesce(trim(p->>'aluno_email'),'') !~ '^[^\s@]+@[^\s@]+\.[^\s@]{2,}$' then raise exception 'e-mail inválido'; end if;
  if length(regexp_replace(coalesce(p->>'aluno_telefone',''),'\D','','g')) not between 12 and 13 then raise exception 'telefone inválido'; end if;
  if jsonb_typeof(p->'acessos') <> 'array' or jsonb_array_length(p->'acessos') = 0 then raise exception 'ao menos um produto'; end if;
  if jsonb_array_length(p->'acessos') > 10 then raise exception 'produtos demais'; end if;
  if coalesce(jsonb_array_length(p->'bonus'),0) = 0 and coalesce((p->>'sem_bonus')::boolean,false) = false then
    raise exception 'bônus ou "sem bônus" obrigatório';
  end if;
  if jsonb_array_length(coalesce(p->'bonus','[]'::jsonb)) > 30 then raise exception 'bônus demais'; end if;
  if v_forma like '%_recorrente' and (p->>'parcelas_qtd' is null or p->>'parcela_valor' is null or p->>'primeiro_vencimento' is null) then
    raise exception 'recorrência incompleta';
  end if;

  select r.nomes, r.obs into v_bonus, v_bobs
  from public.bonus_resolver(p->'bonus', p->'bonus_obs', p->>'vendedor') r;

  insert into public.vendas (
    vendedor, tipo, data_venda, aluno_nome, aluno_email, aluno_telefone, aluno_documento,
    aluno_instagram, aluno_especialidade, aluno_cidade, valor_total, forma_pagamento, plataforma,
    cartao_parcelas, entrada_valor, entrada_forma, parcelas_qtd, parcela_valor, primeiro_vencimento,
    pagamento_detalhes, bonus, bonus_obs, observacoes, origem_lead
  ) values (
    left(trim(p->>'vendedor'),120), p->>'tipo', (p->>'data_venda')::date,
    left(trim(p->>'aluno_nome'),200), lower(left(trim(p->>'aluno_email'),200)), left(p->>'aluno_telefone',20),
    left(nullif(p->>'aluno_documento',''),20), left(nullif(p->>'aluno_instagram',''),80),
    left(nullif(p->>'aluno_especialidade',''),120), left(nullif(p->>'aluno_cidade',''),120),
    (p->>'valor_total')::numeric, v_forma, left(trim(p->>'plataforma'),60),
    case when v_forma = 'cartao' then (p->>'cartao_parcelas')::int end,
    case when v_forma like '%_recorrente' then (p->>'entrada_valor')::numeric end,
    case when v_forma like '%_recorrente' then nullif(p->>'entrada_forma','') end,
    case when v_forma like '%_recorrente' then (p->>'parcelas_qtd')::int end,
    case when v_forma like '%_recorrente' then (p->>'parcela_valor')::numeric end,
    case when v_forma like '%_recorrente' then (p->>'primeiro_vencimento')::date end,
    left(nullif(p->>'pagamento_detalhes',''),2000),
    v_bonus, v_bobs,
    left(nullif(p->>'observacoes',''),4000),
    left(nullif(trim(p->>'origem_lead'),''),120)
  ) returning id into v_id;

  for a in select * from jsonb_array_elements(p->'acessos') loop
    v_inicio := (a->>'inicio')::date;
    v_meses := nullif(a->>'duracao_meses','')::int;
    insert into public.venda_acessos (venda_id, produto, produto_detalhe, inicio, duracao_meses, fim)
    values (
      v_id, a->>'produto', left(nullif(a->>'produto_detalhe',''),200), v_inicio, v_meses,
      case when v_meses is null then v_inicio else (v_inicio + make_interval(months => v_meses))::date end
    );
  end loop;

  -- cronograma: o que o formulário mandou, ou montado pelo jeito de pagar
  perform public.venda_pagamentos_salvar(v_id,
    case when jsonb_typeof(p->'pagamentos') = 'array' and jsonb_array_length(p->'pagamentos') > 0
         then p->'pagamentos' else public.venda_pagamentos_padrao(v_id) end,
    left(trim(p->>'vendedor'),120));

  return v_id;
end;
$function$;

CREATE OR REPLACE FUNCTION public.venda_editar(p_email text, p_senha text, p_venda_id uuid, p jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_nome text;
  a jsonb;
  v_meses int;
  v_inicio date;
  v_conf boolean;
  v_ids uuid[];
  v_bonus text[];
  v_bobs jsonb;
begin
  select nome into v_nome from public.usuarios where email = p_email and senha = p_senha;
  if v_nome is null then raise exception 'não autorizado'; end if;
  if not exists (select 1 from public.vendas where id = p_venda_id) then raise exception 'venda não encontrada'; end if;

  if p ? 'aluno_nome' and coalesce(trim(p->>'aluno_nome'),'') = '' then raise exception 'nome obrigatório'; end if;
  if p ? 'aluno_email' and coalesce(trim(p->>'aluno_email'),'') !~ '^[^\s@]+@[^\s@]+\.[^\s@]{2,}$' then raise exception 'e-mail inválido'; end if;
  if p ? 'aluno_telefone' and nullif(p->>'aluno_telefone','') is not null
     and length(regexp_replace(p->>'aluno_telefone','\D','','g')) not between 12 and 13 then raise exception 'telefone inválido'; end if;

  if p ? 'bonus' then
    if jsonb_typeof(p->'bonus') = 'array' and jsonb_array_length(p->'bonus') > 30 then raise exception 'bônus demais'; end if;
    select r.nomes, r.obs into v_bonus, v_bobs
    from public.bonus_resolver(p->'bonus', p->'bonus_obs', v_nome) r;
  end if;

  update public.vendas set
    vendedor            = case when p ? 'vendedor' then left(nullif(trim(p->>'vendedor'),''),120) else vendedor end,
    valor_total         = case when p ? 'valor_total' then nullif(p->>'valor_total','')::numeric else valor_total end,
    forma_pagamento     = case when p ? 'forma_pagamento' then nullif(p->>'forma_pagamento','') else forma_pagamento end,
    plataforma          = case when p ? 'plataforma' then left(nullif(trim(p->>'plataforma'),''),60) else plataforma end,
    data_venda          = case when p ? 'data_venda' then (p->>'data_venda')::date else data_venda end,
    tipo                = case when p ? 'tipo' then p->>'tipo' else tipo end,
    status              = case when p ? 'status' then p->>'status' else status end,
    aluno_nome          = case when p ? 'aluno_nome' then left(regexp_replace(trim(p->>'aluno_nome'),'\s+',' ','g'),200) else aluno_nome end,
    aluno_email         = case when p ? 'aluno_email' then lower(left(trim(p->>'aluno_email'),200)) else aluno_email end,
    aluno_telefone      = case when p ? 'aluno_telefone' then left(nullif(regexp_replace(p->>'aluno_telefone','\D','','g'),''),20) else aluno_telefone end,
    aluno_documento     = case when p ? 'aluno_documento' then left(nullif(regexp_replace(coalesce(p->>'aluno_documento',''),'\D','','g'),''),20) else aluno_documento end,
    aluno_instagram     = case when p ? 'aluno_instagram' then left(nullif(trim(p->>'aluno_instagram'),''),80) else aluno_instagram end,
    aluno_especialidade = case when p ? 'aluno_especialidade' then left(nullif(trim(p->>'aluno_especialidade'),''),120) else aluno_especialidade end,
    aluno_cidade        = case when p ? 'aluno_cidade' then left(nullif(trim(p->>'aluno_cidade'),''),120) else aluno_cidade end,
    cartao_parcelas     = case when p ? 'cartao_parcelas' then nullif(p->>'cartao_parcelas','')::int else cartao_parcelas end,
    entrada_valor       = case when p ? 'entrada_valor' then nullif(p->>'entrada_valor','')::numeric else entrada_valor end,
    entrada_forma       = case when p ? 'entrada_forma' then nullif(p->>'entrada_forma','') else entrada_forma end,
    parcelas_qtd        = case when p ? 'parcelas_qtd' then nullif(p->>'parcelas_qtd','')::int else parcelas_qtd end,
    parcela_valor       = case when p ? 'parcela_valor' then nullif(p->>'parcela_valor','')::numeric else parcela_valor end,
    primeiro_vencimento = case when p ? 'primeiro_vencimento' then nullif(p->>'primeiro_vencimento','')::date else primeiro_vencimento end,
    pagamento_detalhes  = case when p ? 'pagamento_detalhes' then left(nullif(trim(p->>'pagamento_detalhes'),''),2000) else pagamento_detalhes end,
    bonus               = case when p ? 'bonus' then v_bonus else bonus end,
    bonus_obs           = case when p ? 'bonus' then v_bobs else bonus_obs end,
    observacoes         = case when p ? 'observacoes' then left(nullif(trim(p->>'observacoes'),''),4000) else observacoes end,
    origem_lead         = case when p ? 'origem_lead' then left(nullif(trim(p->>'origem_lead'),''),120) else origem_lead end,
    updated_at = now(),
    updated_by = v_nome
  where id = p_venda_id;

  if jsonb_typeof(p->'acessos') = 'array' then
    if jsonb_array_length(p->'acessos') = 0 then raise exception 'ao menos um produto'; end if;
    if jsonb_array_length(p->'acessos') > 10 then raise exception 'produtos demais'; end if;

    select coalesce(array_agg((x->>'id')::uuid), '{}') into v_ids
    from jsonb_array_elements(p->'acessos') x where nullif(x->>'id','') is not null;
    delete from public.venda_acessos where venda_id = p_venda_id and not (id = any(v_ids));

    for a in select * from jsonb_array_elements(p->'acessos') loop
      v_inicio := (a->>'inicio')::date;
      v_meses := nullif(a->>'duracao_meses','')::int;
      v_conf := coalesce((a->>'a_confirmar')::boolean, false);
      if v_inicio is null then raise exception 'início do acesso obrigatório'; end if;
      if v_meses is not null and v_meses not between 1 and 120 then raise exception 'duração inválida'; end if;
      if a->>'produto' = 'outro' and coalesce(trim(a->>'produto_detalhe'),'') = '' then raise exception 'descreva o produto "outro"'; end if;

      if nullif(a->>'id','') is not null then
        update public.venda_acessos set
          produto = coalesce(nullif(a->>'produto',''), produto),
          produto_detalhe = case when a ? 'produto_detalhe' then left(nullif(trim(a->>'produto_detalhe'),''),200) else produto_detalhe end,
          inicio = v_inicio,
          duracao_meses = case when v_conf then null else v_meses end,
          a_confirmar = v_conf,
          fim = case
            when v_conf then null
            when v_meses is null then v_inicio
            else (v_inicio + make_interval(months => v_meses))::date
          end
        where id = (a->>'id')::uuid and venda_id = p_venda_id;
      else
        insert into public.venda_acessos (venda_id, produto, produto_detalhe, inicio, duracao_meses, a_confirmar, fim)
        values (
          p_venda_id, a->>'produto', left(nullif(trim(a->>'produto_detalhe'),''),200), v_inicio,
          case when v_conf then null else v_meses end, v_conf,
          case
            when v_conf then null
            when v_meses is null then v_inicio
            else (v_inicio + make_interval(months => v_meses))::date
          end
        );
      end if;
    end loop;
  end if;

  if p ? 'pagamentos' then
    perform public.venda_pagamentos_salvar(p_venda_id, p->'pagamentos', v_nome);
  end if;
end;
$function$;

CREATE OR REPLACE FUNCTION public.onboarding_listar(p_email text, p_senha text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  if not exists (select 1 from public.usuarios where email = p_email and senha = p_senha) then
    raise exception 'não autorizado';
  end if;

  return coalesce((
    select jsonb_agg(
      to_jsonb(v)
      || jsonb_build_object(
        'acessos', coalesce((
          select jsonb_agg(jsonb_build_object(
            'id', a.id, 'produto', a.produto, 'produto_detalhe', a.produto_detalhe,
            'inicio', a.inicio, 'duracao_meses', a.duracao_meses, 'fim', a.fim, 'a_confirmar', a.a_confirmar
          ) order by a.inicio, a.produto)
          from public.venda_acessos a where a.venda_id = v.id
        ), '[]'::jsonb),
        'pagamentos', coalesce((
          select jsonb_agg(jsonb_build_object(
            'id', pg.id, 'vencimento', pg.vencimento, 'valor', pg.valor, 'forma', pg.forma, 'status', pg.status,
            'recebido_em', pg.recebido_em, 'berry_tx', pg.berry_tx, 'obs', pg.obs
          ) order by pg.vencimento, pg.created_at)
          from public.venda_pagamentos pg where pg.venda_id = v.id
        ), '[]'::jsonb),
        'chamado', o.chamado,
        'onboarding_status', o.onboarding_status,
        'form_pos', o.form_pos,
        'observacao', o.observacao,
        'ob_updated_at', o.updated_at,
        'ob_updated_by', o.updated_by
      )
      order by v.data_venda desc, v.created_at desc
    )
    from public.vendas v
    left join public.onboarding o on o.venda_id = v.id
  ), '[]'::jsonb);
end;
$function$;

create or replace function public.central_vendas_leitura(p_chave text, p_desde date default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_quem text;
  v_res jsonb;
begin
  select nome into v_quem from public.rotina_chaves
  where nome like 'leitura\_%' and hash = encode(sha256(convert_to(coalesce(p_chave, ''), 'UTF8')), 'hex');
  if v_quem is null then raise exception 'não autorizado'; end if;

  select coalesce(jsonb_agg(jsonb_build_object(
      'venda_id', v.id,
      'data_venda', v.data_venda,
      'tipo', v.tipo,
      'status', v.status,
      'closer', v.vendedor,
      'aluno_nome', v.aluno_nome,
      'aluno_email', v.aluno_email,
      'aluno_telefone', v.aluno_telefone,
      'aluno_instagram', v.aluno_instagram,
      'aluno_especialidade', v.aluno_especialidade,
      'aluno_cidade', v.aluno_cidade,
      'valor_total', v.valor_total,
      'forma_pagamento', v.forma_pagamento,
      'cartao_parcelas', v.cartao_parcelas,
      'plataforma', v.plataforma,
      'bonus', to_jsonb(v.bonus),
      'bonus_detalhes', v.bonus_obs,
      'acessos', coalesce((
        select jsonb_agg(jsonb_build_object(
          'produto', a.produto, 'produto_detalhe', a.produto_detalhe, 'inicio', a.inicio,
          'duracao_meses', a.duracao_meses, 'fim', a.fim, 'a_confirmar', a.a_confirmar
        ) order by a.inicio, a.produto)
        from public.venda_acessos a where a.venda_id = v.id
      ), '[]'::jsonb),
      'pagamentos', coalesce((
          select jsonb_agg(jsonb_build_object(
            'id', pg.id, 'vencimento', pg.vencimento, 'valor', pg.valor, 'forma', pg.forma, 'status', pg.status,
            'recebido_em', pg.recebido_em, 'obs', pg.obs
          ) order by pg.vencimento, pg.created_at)
          from public.venda_pagamentos pg where pg.venda_id = v.id
        ), '[]'::jsonb),
      'observacoes', v.observacoes,
      'origem_lead', v.origem_lead,
      'origem', v.origem,
      'atualizada_em', coalesce(v.updated_at, v.created_at)
    ) order by v.data_venda desc, v.created_at desc), '[]'::jsonb)
  into v_res
  from public.vendas v
  where p_desde is null or v.data_venda >= p_desde;

  insert into public.leitura_externa_log (quem, desde, linhas) values (v_quem, p_desde, jsonb_array_length(v_res));
  return v_res;
end;
$$;

-- Histórico: concilia pagamentos da Berry com os cronogramas (só dá baixa em pendentes; não cria nada).
create or replace function public.pagamentos_conciliar_historico(p_chave text, p_transacoes jsonb, p_aplicar boolean default false)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  g record;
  v_c jsonb;
  v_res jsonb := '[]';
begin
  if not exists (select 1 from public.rotina_chaves
                 where nome = 'berry' and hash = encode(sha256(convert_to(coalesce(p_chave, ''), 'UTF8')), 'hex')) then
    raise exception 'não autorizado';
  end if;
  for g in
    with tx as (
      select t->>'id' as id,
        (coalesce(t->>'paid_at', t->>'created_at')::timestamptz at time zone 'America/Sao_Paulo')::date as dia,
        coalesce(t->>'paid_at', t->>'created_at')::timestamptz as pago_em,
        lower(trim(t#>>'{customer,email}')) as email,
        nullif(regexp_replace(coalesce(t#>>'{customer,document}', ''), '\D', '', 'g'), '') as doc,
        nullif(right(regexp_replace(coalesce(t#>>'{customer,phone}', ''), '\D', '', 'g'), 8), '') as tel8,
        trim(t#>>'{customer,name}') as nome,
        coalesce((t#>>'{amounts,subtotal}')::bigint, 0) as subtotal
      from jsonb_array_elements(p_transacoes) t
      where t->>'status' = 'paid'
        and not exists (select 1 from public.vendas v where v.import_ref like 'berry:%' and position(t->>'id' in v.import_ref) > 0)
        and not exists (select 1 from public.venda_pagamentos p where position(t->>'id' in coalesce(p.berry_tx, '')) > 0)
    )
    select coalesce(doc, email) as comprador, dia, array_agg(id order by pago_em) as ids,
      array_agg(distinct email) filter (where email is not null) as emails,
      array_agg(distinct doc) filter (where doc is not null) as docs,
      array_agg(distinct tel8) filter (where tel8 is not null) as tels,
      sum(subtotal) as total, (array_agg(nome order by pago_em))[1] as nome
    from tx group by 1, 2 order by 2
  loop
    v_c := public.pagamento_conciliar(g.emails, g.docs, g.tels, g.ids, g.total::bigint, g.dia, p_aplicar);
    if v_c is not null then
      v_res := v_res || (v_c || jsonb_build_object('dia', g.dia, 'pagante', g.nome, 'total', rotina_brl(g.total)));
    end if;
  end loop;
  return v_res;
end;
$$;
revoke all on function public.pagamentos_conciliar_historico(text, jsonb, boolean) from public;
grant execute on function public.pagamentos_conciliar_historico(text, jsonb, boolean) to anon, authenticated;

-- Vendas que já existem: cronograma montado pelos dados de pagamento (uma vez só, para quem ainda não tem)
do $do$
declare r record;
begin
  for r in select v.id from public.vendas v
           where v.valor_total is not null and not exists (select 1 from public.venda_pagamentos p where p.venda_id = v.id)
  loop
    perform public.venda_pagamentos_salvar(r.id, public.venda_pagamentos_padrao(r.id), 'Cronograma inicial (dados da venda)');
  end loop;
end
$do$;

notify pgrst, 'reload schema';
