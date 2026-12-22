-- Пустая тестовая БД. Сначала проверяем старый интерфейс и оставляем одну выплату до миграции.
\ir project_extras.sql
reset role;
alter table public.projects add column client_id uuid, add column executors jsonb default '[]';
update public.projects set client_id='00000000-0000-0000-0000-000000000005';
insert into public.project_extras (project_id,payment_id,recipient_id,kind,amount,paid_on)
  select id,'10000000-0000-0000-0000-000000000007',owner_id,'agency',100,current_date from public.projects;
\ir ../migrations/20261222_0002_extra_recipients.sql
set role authenticated;
set test.employee = 'true';
do $$
declare
  pid uuid := '00000000-0000-0000-0000-000000000001';
  old_rows jsonb;
  payments jsonb := '[
    {"id":"10000000-0000-0000-0000-000000000001","kind":"agency","amount":"15000.01","paidOn":"2026-12-22",
     "parts":[{"recipientType":"executor","recipientName":"  Иван  ","amount":"10000.01"},
              {"recipientType":"client","recipientName":"Заказчик","clientId":"00000000-0000-0000-0000-000000000005","amount":5000}]},
    {"id":"10000000-0000-0000-0000-000000000002","kind":"other","amount":6000,"paidOn":"2026-12-22",
     "parts":[{"userId":"00000000-0000-0000-0000-000000000002","amount":1000},
              {"userId":"00000000-0000-0000-0000-000000000003","amount":2000},
              {"recipientType":"person","recipientName":"Анна","amount":3000}]}]';
  snapshot jsonb;
  invalid jsonb;
begin
  select jsonb_agg(to_jsonb(t)-'project_id'-'recipient_key'-'recipient_type'-'recipient_name'-'recipient_client_id') into old_rows
    from public.project_extras t;
  assert jsonb_array_length(old_rows)=1 and old_rows->0->>'amount'='100.00';
  snapshot := public.set_project_extras(pid,payments,old_rows);
  assert jsonb_array_length(snapshot)=5;
  assert public.set_project_extras(pid,payments,old_rows) @> snapshot;
  assert (select sum(amount)=21000.01 and sum(amount) filter (where recipient_id=auth.uid())=1000 from public.project_extras);
  assert (select count(*)=1 from public.project_extras where recipient_name='Иван' and recipient_id is null and amount=10000.01);
  assert (select count(*)=1 from public.project_extras where recipient_type='client' and recipient_id is null and amount=5000);
  foreach invalid in array array[
    jsonb_set(payments,'{0,parts,0,recipientName}','"   "'),
    jsonb_set(payments,'{0,parts,0,recipientName}','"Заказчик"'),
    jsonb_set(payments,'{0,parts,1,clientId}','"00000000-0000-0000-0000-000000000008"'),
    jsonb_set(payments,'{0,parts,0,userId}','"00000000-0000-0000-0000-000000000002"'),
    jsonb_set(payments,'{0,parts,0,amount}','1'),
    jsonb_set(payments,'{0,note}','"abort"')
  ] loop
    begin
      perform public.set_project_extras(pid,invalid,snapshot);
      assert false, 'accepted invalid data';
    exception when raise_exception or check_violation then null; end;
  end loop;
  begin
    perform public.set_project_extras(pid,'[]',old_rows);
    assert false,'old client overwrite';
  exception when raise_exception then null; end;
  perform set_config('test.uid','00000000-0000-0000-0000-000000000003',true);
  assert (select count(*)=1 and sum(amount)=2000 from public.project_extras);
  assert public.my_external_extras()='[{"kind":"other","amount":2000,"paidOn":"2026-12-22"}]'::jsonb;
  perform set_config('test.uid','00000000-0000-0000-0000-000000000005',true);
  assert (select count(*)=0 from public.project_extras);
  assert public.my_external_extras()='[]'::jsonb;
  perform set_config('test.uid','00000000-0000-0000-0000-000000000002',true);
  snapshot := public.set_project_extras(pid,jsonb_set(payments,'{1,note}','"updated"'),snapshot);
  assert (select count(*)=3 from public.project_extras where note='updated');
  perform public.set_project_extras(pid,'[]',snapshot);
  assert (select count(*)=0 from public.project_extras);
  assert (select paid_amount=70000 from public.projects where id=pid);
end $$;
