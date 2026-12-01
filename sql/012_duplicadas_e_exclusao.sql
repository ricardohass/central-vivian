-- Vendas duplicadas e exclusão de venda.
-- 1. Excluir venda (só administrador): antes de apagar, a venda inteira (com acessos e onboarding) vai
--    para vendas_excluidas, para dar para recuperar.
-- 2. Junção automática: a rotina da Berry registra sem closer o que pagou e não estava na Central; quando
--    o closer registra a mesma venda depois (mesma pessoa, até 7 dias, mesmo produto), fica a do closer.
--    Ela herda a ligação com a Berry (import_ref) e o onboarding, e a da rotina sai (com cópia guardada).
-- 3. Possíveis duplicadas: mesma pessoa (e-mail, CPF ou telefone), até 7 dias de diferença e pelo menos um
--    produto em comum, só vendas ativas. Par marcado como "não é duplicada" não volta a aparecer.
-- Pode rodar mais de uma vez.

create table if not exists public.vendas_excluidas (
  id bigint generated always as identity primary key,
  venda_id uuid not null,
  dados jsonb not null,
  motivo text,
  excluida_por text,
  excluida_em timestamptz not null default now()
);
alter table public.vendas_excluidas enable row level security;
revoke all on public.vendas_excluidas from anon, authenticated;

create table if not exists public.vendas_duplicadas_ok (
  venda_a uuid not null,
  venda_b uuid not null,
  marcado_por text,
  marcado_em timestamptz not null default now(),
  primary key (venda_a, venda_b)
);
alter table public.vendas_duplicadas_ok enable row level security;
revoke all on public.vendas_duplicadas_ok from anon, authenticated;

-- Guarda a cópia e apaga (acessos e onboarding saem junto, por cascade).
create or replace function public.venda_excluir_interno(p_venda_id uuid, p_por text, p_motivo text)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.vendas_excluidas (venda_id, dados, motivo, excluida_por)
  select v.id,
    to_jsonb(v) || jsonb_build_object(
      'acessos', coalesce((select jsonb_agg(to_jsonb(a)) from public.venda_acessos a where a.venda_id = v.id), '[]'::jsonb),
      'onboarding', (select to_jsonb(o) from public.onboarding o where o.venda_id = v.id)),
    p_motivo, p_por
  from public.vendas v where v.id = p_venda_id;
  if not found then raise exception 'venda não encontrada'; end if;
  delete from public.vendas where id = p_venda_id;
end;
$$;
revoke all on function public.venda_excluir_interno(uuid, text, text) from public, anon, authenticated;

create or replace function public.venda_excluir(p_email text, p_senha text, p_venda_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_nome text;
  v_nivel text;
begin
  select nome, nivel into v_nome, v_nivel from public.usuarios where email = p_email and senha = p_senha;
  if v_nome is null then raise exception 'não autorizado'; end if;
  if v_nivel <> 'adm' then raise exception 'Só administrador pode excluir venda.'; end if;
  perform public.venda_excluir_interno(p_venda_id, v_nome, 'Excluída na Central por ' || v_nome);
end;
$$;

-- Junção automática (roda no fim da transação, depois que todos os acessos da venda nova entraram).
create or replace function public.vendas_juntar_rotina()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  n public.vendas;
  r public.vendas;
  v_doc text;
  v_tel text;
begin
  select * into n from public.vendas where id = new.venda_id;
  if not found or n.vendedor is null or coalesce(n.import_ref, '') like 'berry:%' then return null; end if;
  v_doc := nullif(regexp_replace(coalesce(n.aluno_documento, ''), '\D', '', 'g'), '');
  v_tel := nullif(right(regexp_replace(coalesce(n.aluno_telefone, ''), '\D', '', 'g'), 8), '');

  for r in
    select v.* from public.vendas v
    where v.id <> n.id and v.vendedor is null and v.import_ref like 'berry:%' and v.status = 'ativa'
      and abs(v.data_venda - n.data_venda) <= 7
      and (lower(trim(v.aluno_email)) = lower(trim(n.aluno_email))
           or nullif(regexp_replace(coalesce(v.aluno_documento, ''), '\D', '', 'g'), '') = v_doc
           or nullif(right(regexp_replace(coalesce(v.aluno_telefone, ''), '\D', '', 'g'), 8), '') = v_tel)
      and exists (select 1 from public.venda_acessos a where a.venda_id = v.id and a.produto = new.produto)
  loop
    if not exists (select 1 from public.onboarding where venda_id = n.id) then
      update public.onboarding set venda_id = n.id where venda_id = r.id;
    end if;
    perform public.venda_excluir_interno(r.id, 'Central',
      'Mesma venda registrada depois pelo closer (' || n.vendedor || '): ficou a do closer.');
    update public.vendas set import_ref = r.import_ref where id = n.id and import_ref is null;
  end loop;
  return null;
end;
$$;

drop trigger if exists vendas_juntar_rotina on public.venda_acessos;
create constraint trigger vendas_juntar_rotina
  after insert on public.venda_acessos
  deferrable initially deferred
  for each row execute function public.vendas_juntar_rotina();

create or replace function public.vendas_possiveis_duplicadas()
returns table (venda_a uuid, venda_b uuid, aluno text, data_a date, data_b date,
               closer_a text, closer_b text, valor_a numeric, valor_b numeric, produtos text)
language sql
stable
security definer
set search_path = public
as $$
  with p as (
    select v.id, v.aluno_nome, v.data_venda, v.vendedor, v.valor_total, v.created_at,
      lower(trim(v.aluno_email)) as email,
      nullif(regexp_replace(coalesce(v.aluno_documento, ''), '\D', '', 'g'), '') as doc,
      nullif(right(regexp_replace(coalesce(v.aluno_telefone, ''), '\D', '', 'g'), 8), '') as tel8,
      array(select distinct a.produto from public.venda_acessos a where a.venda_id = v.id) as prods
    from public.vendas v where v.status = 'ativa'
  )
  select a.id, b.id, a.aluno_nome, a.data_venda, b.data_venda, a.vendedor, b.vendedor, a.valor_total, b.valor_total,
    array_to_string(array(select unnest(a.prods) intersect select unnest(b.prods)), ', ')
  from p a join p b on (a.created_at, a.id) < (b.created_at, b.id)
  where abs(a.data_venda - b.data_venda) <= 7
    and (a.email = b.email or a.doc = b.doc or a.tel8 = b.tel8)
    and a.prods && b.prods
    and not exists (select 1 from public.vendas_duplicadas_ok k
                    where k.venda_a = least(a.id, b.id) and k.venda_b = greatest(a.id, b.id))
$$;
revoke all on function public.vendas_possiveis_duplicadas() from public, anon, authenticated;

create or replace function public.vendas_duplicadas_listar(p_email text, p_senha text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if not exists (select 1 from public.usuarios where email = p_email and senha = p_senha) then
    raise exception 'não autorizado';
  end if;
  return coalesce((select jsonb_agg(jsonb_build_object('a', d.venda_a, 'b', d.venda_b, 'produtos', d.produtos))
                   from public.vendas_possiveis_duplicadas() d), '[]'::jsonb);
end;
$$;

create or replace function public.venda_nao_duplicada(p_email text, p_senha text, p_a uuid, p_b uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_nome text;
  v_nivel text;
begin
  select nome, nivel into v_nome, v_nivel from public.usuarios where email = p_email and senha = p_senha;
  if v_nome is null then raise exception 'não autorizado'; end if;
  if v_nivel <> 'adm' then raise exception 'Só administrador pode marcar.'; end if;
  insert into public.vendas_duplicadas_ok (venda_a, venda_b, marcado_por)
  values (least(p_a, p_b), greatest(p_a, p_b), v_nome)
  on conflict do nothing;
end;
$$;

grant execute on function public.venda_excluir(text, text, uuid) to anon, authenticated;
grant execute on function public.vendas_duplicadas_listar(text, text) to anon, authenticated;
grant execute on function public.venda_nao_duplicada(text, text, uuid, uuid) to anon, authenticated;

notify pgrst, 'reload schema';
