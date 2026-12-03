-- Origem do lead em cada venda (social selling, lançamento de novembro, indicação, outro...).
-- O formulário de nova venda pede o campo; a Central mostra na ficha, edita e exporta no CSV.
-- registrar_venda e venda_editar abaixo são as versões que estavam no banco em 03/12/2026, só com origem_lead a mais.
-- A leitura externa (sql/011) passa a devolver origem_lead também.
-- Pode rodar mais de uma vez.

alter table public.vendas add column if not exists origem_lead text;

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

notify pgrst, 'reload schema';
