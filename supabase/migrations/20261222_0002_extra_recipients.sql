-- Внешние получатели учитываются по имени на момент назначения. Они не получают
-- учётную запись, права на проект или строку дохода сотрудника.
begin;
alter table public.project_extras
  drop constraint project_extras_pkey,
  alter column recipient_id drop not null,
  add column recipient_type text,
  add column recipient_name text,
  add column recipient_client_id uuid;
alter table public.project_extras
  add column recipient_key text generated always as (
    coalesce(recipient_id::text, 'name:' || lower(btrim(recipient_name)))
  ) stored,
  add constraint project_extras_recipient_check check (
    (recipient_id is not null and recipient_type is null and recipient_name is null and recipient_client_id is null)
    or (recipient_id is null and recipient_type is not null and recipient_type in ('client','executor','person')
      and recipient_name is not null and length(btrim(recipient_name)) between 1 and 200
      and (recipient_client_id is null or recipient_type='client'))
  );
alter table public.project_extras add primary key (project_id,payment_id,recipient_key);
create unique index project_extras_one_client on public.project_extras(project_id,payment_id,recipient_client_id)
  where recipient_client_id is not null;

-- NULL в recipient_id исключает внешнюю часть из прав и личных доходов
-- сотрудников. Действующие RLS и my_external_extras продолжают работать.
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
  recipient_type_value text;
  recipient_name_value text;
  client_ref uuid;
  project_client uuid;
  project_executors jsonb;
  allocated numeric;
  item jsonb;
  seen uuid[] := '{}';
begin
  select p.client_id, p.executors into project_client, project_executors
    from public.projects p where p.id = p_project_id and p.owner_id = auth.uid()
    and public.is_approved() for update;
  if not found then raise exception 'Доплаты меняет только владелец проекта'; end if;
  if jsonb_typeof(p_rows) is distinct from 'array' or jsonb_typeof(p_expected) is distinct from 'array'
    then raise exception 'Нужен список доплат'; end if;
  select coalesce(jsonb_agg(jsonb_strip_nulls(to_jsonb(e) - 'project_id' - 'recipient_key')), '[]') into previous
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
      recipient := nullif(part->>'userId','')::uuid;
      recipient_type_value := part->>'recipientType';
      recipient_name_value := btrim(part->>'recipientName');
      client_ref := (part->>'clientId')::uuid;
      if recipient is null then
        if coalesce(recipient_type_value,'') not in ('client','executor','person')
           or jsonb_typeof(part->'recipientName') is distinct from 'string'
           or length(recipient_name_value) not between 1 and 200
           or recipient_name_value !~ '[^[:space:]]'
           or (client_ref is not null and recipient_type_value <> 'client')
        then raise exception 'Укажите имя получателя'; end if;
      elsif recipient_type_value is not null or recipient_name_value is not null or client_ref is not null then
        raise exception 'Выберите одного получателя для каждой части';
      end if;
      if coalesce(part->>'amount','') !~ '^[0-9]{1,12}([.][0-9]{1,2})?$'
         or (part->>'amount')::numeric <= 0 then raise exception 'Проверьте получателя и его сумму'; end if;
      item := jsonb_strip_nulls(jsonb_build_object('payment_id',(pay->>'id')::uuid, 'recipient_id',recipient,
        'recipient_type',recipient_type_value,'recipient_name',recipient_name_value,'recipient_client_id',client_ref,
        'kind',pay->>'kind','paid_on',(pay->>'paidOn')::date, 'note',coalesce(pay->>'note',''),
        'amount',(part->>'amount')::numeric));
      if client_ref is not null and client_ref is distinct from project_client
         and not (previous @> jsonb_build_array(jsonb_build_object(
           'payment_id',(pay->>'id')::uuid,'recipient_client_id',client_ref,'recipient_name',recipient_name_value)))
      then raise exception 'Заказчик изменился. Выберите получателя заново'; end if;
      -- Ранее назначенную часть можно сохранить без изменений при выходе участника.
      if recipient <> auth.uid() and not (previous @> jsonb_build_array(item)) then
        if not exists (
          select 1 from public.profiles pf where pf.id=recipient and pf.approved and
            (pf.role='admin' or exists (select 1 from public.user_roles ur where ur.user_id=recipient and ur.role='employee'))
        ) then raise exception 'Выберите сотрудника с активным аккаунтом'; end if;
        if not exists (select 1 from public.project_members where project_id=p_project_id and user_id=recipient)
        and not exists (select 1 from public.project_shares where project_id=p_project_id and participant_user_id=recipient)
        and not exists (select 1 from jsonb_array_elements(project_executors) ex where ex->>'userId'=recipient::text)
        then raise exception 'Выберите участника проекта'; end if;
      end if;
      allocated := allocated + (part->>'amount')::numeric;
      proposed := proposed || jsonb_build_array(item);
    end loop;
    if allocated <> (pay->>'amount')::numeric then raise exception 'Распределите всю сумму доплаты'; end if;
  end loop;
  if exists (select 1 from jsonb_array_elements(proposed) r group by r->>'payment_id',
    coalesce(r->>'recipient_id', 'name:' || lower(r->>'recipient_name')) having count(*)>1)
    then raise exception 'Получатель указан дважды'; end if;
  if previous @> proposed and proposed @> previous then return previous; end if;
  if not (previous @> p_expected and p_expected @> previous)
    then raise exception 'Доплаты уже изменились. Откройте объект заново'; end if;
  delete from public.project_extras where project_id=p_project_id;
  insert into public.project_extras(project_id,payment_id,recipient_id,recipient_type,recipient_name,recipient_client_id,kind,paid_on,note,amount)
    select p_project_id,payment_id,recipient_id,recipient_type,recipient_name,recipient_client_id,kind,paid_on,note,amount
    from jsonb_to_recordset(proposed) r(payment_id uuid,recipient_id uuid,recipient_type text,recipient_name text,recipient_client_id uuid,kind text,paid_on date,note text,amount numeric);
  return (select coalesce(jsonb_agg(jsonb_strip_nulls(to_jsonb(t) - 'project_id' - 'recipient_key')), '[]') from public.project_extras t where project_id=p_project_id);
end $$;
revoke all on function public.set_project_extras(uuid,jsonb,jsonb) from public, anon;
grant execute on function public.set_project_extras(uuid,jsonb,jsonb) to authenticated;
notify pgrst,'reload schema';
commit;
