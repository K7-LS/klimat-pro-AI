-- Отдельные поступления. Одна строка на получателя, никаких триггеров paid_amount.
begin;
create table if not exists public.project_extras (
  project_id uuid not null references public.projects(id) on delete cascade,
  payment_id uuid not null,
  recipient_id uuid not null,
  kind text not null check (kind in ('agency','other')),
  paid_on date not null check (isfinite(paid_on)),
  amount numeric(14,2) not null check (amount > 0),
  note text not null default '',
  primary key (project_id, payment_id, recipient_id)
);
create index if not exists project_extras_recipient_idx on public.project_extras(recipient_id);
alter table public.project_extras enable row level security;
revoke all on public.project_extras from public, anon, authenticated;
grant select on public.project_extras to authenticated;
drop policy if exists extras_read on public.project_extras;
create policy extras_read on public.project_extras for select to authenticated using (
  public.is_approved() and exists (
    select 1 from public.projects p where p.id = project_id and (
      p.owner_id = auth.uid() or ((public.is_employee() or public.is_admin()) and recipient_id = auth.uid())
    )
  )
);

-- Участник может иметь долю в закрытом проекте. Для личной сводки
-- выдаём только его собственные поступления, без объекта и заметок.
create or replace function public.my_external_extras()
returns jsonb language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select coalesce(jsonb_agg(jsonb_build_object('amount', e.amount, 'kind', e.kind, 'paidOn', e.paid_on)), '[]')
  from public.project_extras e join public.projects p on p.id=e.project_id
  where e.recipient_id=auth.uid() and p.owner_id<>auth.uid() and p.stage is distinct from 'Архив'
    and public.is_approved() and (public.is_employee() or public.is_admin());
$$;
revoke all on function public.my_external_extras() from public, anon;
grant execute on function public.my_external_extras() to authenticated;

-- p_expected — все ранее прочитанные строки без project_id. Повтор после
-- потери ответа допустим, устаревшая форма не перезапишет чужие изменения.
create or replace function public.set_project_extras(p_project_id uuid, p_rows jsonb, p_expected jsonb)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  previous jsonb;
  proposed jsonb := '[]';
  pay jsonb;
  part jsonb;
  recipient uuid;
  allocated numeric;
  item jsonb;
  seen uuid[] := '{}';
begin
  perform 1 from public.projects where id = p_project_id and owner_id = auth.uid()
    and public.is_approved() for update;
  if not found then raise exception 'Доплаты меняет только владелец проекта'; end if;
  if jsonb_typeof(p_rows) is distinct from 'array' or jsonb_typeof(p_expected) is distinct from 'array'
    then raise exception 'Нужен список доплат'; end if;
  select coalesce(jsonb_agg(to_jsonb(e) - 'project_id'), '[]') into previous
    from public.project_extras e where project_id = p_project_id;
  for pay in select value from jsonb_array_elements(p_rows) loop
    if (pay->>'id')::uuid = any(seen) or pay->>'id' is null
       or coalesce(pay->>'kind','') not in ('agency','other')
       or coalesce(pay->>'paidOn','') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
       or coalesce(pay->>'amount','') !~ '^[0-9]{1,12}([.][0-9]{1,2})?$'
       or (pay->>'amount')::numeric <= 0
       or jsonb_typeof(pay->'parts') is distinct from 'array'
    then raise exception 'Проверьте реквизиты доплаты'; end if;
    seen := array_append(seen,(pay->>'id')::uuid);
    allocated := 0;
    for part in select value from jsonb_array_elements(pay->'parts') loop
      recipient := (part->>'userId')::uuid;
      if recipient is null or coalesce(part->>'amount','') !~ '^[0-9]{1,12}([.][0-9]{1,2})?$'
         or (part->>'amount')::numeric <= 0 then raise exception 'Проверьте получателя и его сумму'; end if;
      item := jsonb_build_object('payment_id',(pay->>'id')::uuid, 'recipient_id',recipient,
        'kind',pay->>'kind','paid_on',(pay->>'paidOn')::date, 'note',coalesce(pay->>'note',''),
        'amount',(part->>'amount')::numeric);
      -- Ранее назначенную часть можно сохранить без изменений при выходе участника.
      if recipient <> auth.uid() and not (previous @> jsonb_build_array(item)) then
        if not exists (
          select 1 from public.profiles pf where pf.id=recipient and pf.approved and
            (pf.role='admin' or exists (select 1 from public.user_roles ur where ur.user_id=recipient and ur.role='employee'))
        ) then raise exception 'Выберите сотрудника с активным аккаунтом'; end if;
        if not exists (select 1 from public.project_members where project_id=p_project_id and user_id=recipient)
        and not exists (select 1 from public.project_shares where project_id=p_project_id and participant_user_id=recipient)
        then raise exception 'Получатель не входит в команду проекта и не имеет доли'; end if;
      end if;
      allocated := allocated + (part->>'amount')::numeric;
      proposed := proposed || jsonb_build_array(item);
    end loop;
    if allocated <> (pay->>'amount')::numeric then raise exception 'Распределите всю сумму доплаты'; end if;
  end loop;
  if exists (select 1 from jsonb_array_elements(proposed) r group by r->>'payment_id', r->>'recipient_id' having count(*)>1)
    then raise exception 'Получатель указан дважды'; end if;
  if previous @> proposed and proposed @> previous then return previous; end if;
  if not (previous @> p_expected and p_expected @> previous)
    then raise exception 'Доплаты уже изменились. Откройте объект заново'; end if;
  delete from public.project_extras where project_id=p_project_id;
  insert into public.project_extras(project_id,payment_id,recipient_id,kind,paid_on,note,amount)
    select p_project_id,payment_id,recipient_id,kind,paid_on,note,amount
    from jsonb_to_recordset(proposed) r(payment_id uuid,recipient_id uuid,kind text,paid_on date,note text,amount numeric);
  return (select coalesce(jsonb_agg(to_jsonb(t)-'project_id'), '[]') from public.project_extras t where project_id=p_project_id);
end $$;
revoke all on function public.set_project_extras(uuid,jsonb,jsonb) from public, anon;
grant execute on function public.set_project_extras(uuid,jsonb,jsonb) to authenticated;
commit;
