-- Leitura das vendas para agentes externos (ex.: Jarvis/Ariadne, do João Paulo).
-- Só leitura, só vendas e negociação: produto e tempo de acesso, bônus, valor e forma de pagamento,
-- closer e contato do aluno (nome, e-mail, telefone, Instagram, especialidade, cidade). CPF/CNPJ não sai.
-- Cada parceiro tem uma chave própria em rotina_chaves (nome 'leitura_<quem>'; só o hash fica no banco).
-- Cortar o acesso: delete from public.rotina_chaves where nome = 'leitura_<quem>';
-- Cada consulta fica registrada em leitura_externa_log.
-- Pode rodar mais de uma vez.

create table if not exists public.leitura_externa_log (
  id bigint generated always as identity primary key,
  em timestamptz not null default now(),
  quem text not null,
  desde date,
  linhas int
);
alter table public.leitura_externa_log enable row level security;
revoke all on public.leitura_externa_log from anon, authenticated;

-- p_desde: só vendas com data_venda a partir dessa data (nulo = todas).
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

revoke all on function public.central_vendas_leitura(text, date) from public;
grant execute on function public.central_vendas_leitura(text, date) to anon, authenticated;

notify pgrst, 'reload schema';
