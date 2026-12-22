-- psql -X -v ON_ERROR_STOP=1 -f project_extras.sql, только пустая одноразовая БД.
create role anon;
create role authenticated;
create schema auth;
create function auth.uid() returns uuid language sql stable as $$ select current_setting('test.uid')::uuid $$;
grant usage on schema auth to authenticated;
create function public.is_approved() returns boolean language sql stable as $$ select true $$;
create function public.is_employee() returns boolean language sql stable as $$ select current_setting('test.employee')::boolean $$;
create function public.is_admin() returns boolean language sql stable as $$ select false $$;
create table public.projects(id uuid primary key,owner_id uuid, paid_amount numeric,stage text,visibility text);
create table public.profiles(id uuid,approved boolean,role text);
create table public.user_roles(user_id uuid,role text);
create table public.project_members(project_id uuid, user_id uuid);
create table public.project_shares(project_id uuid, participant_user_id uuid);
grant select on public.projects to authenticated;
insert into public.projects values ('00000000-0000-0000-0000-000000000001','00000000-0000-0000-0000-000000000002',70000,'В работе','team');
insert into public.project_members select id,'00000000-0000-0000-0000-000000000003' from public.projects;
insert into public.project_shares select id,'00000000-0000-0000-0000-000000000004' from public.projects;
insert into public.profiles select user_id,true,'user' from public.project_members
  union all select participant_user_id,true,'user' from public.project_shares;
insert into public.user_roles select id,'employee' from public.profiles;
alter table public.projects enable row level security;
grant select on public.project_members to authenticated;
create policy projects_select on public.projects for select to authenticated using (
  owner_id=auth.uid() or (visibility='team' and exists (
    select 1 from public.project_members pm where pm.project_id=id and pm.user_id=auth.uid())));
\ir ../migrations/20261222_0001_project_extras.sql
-- Вынужденная ошибка записи после DELETE для проверки отката.
alter table public.project_extras add constraint test_abort check (note <> 'abort');

set role authenticated;
set test.employee = 'true';
set test.uid = '00000000-0000-0000-0000-000000000002';
do $$
declare
  pid uuid := '00000000-0000-0000-0000-000000000001';
  payments jsonb := '[
    {"id":"10000000-0000-0000-0000-000000000001","kind":"agency","amount":"15000.01","paidOn":"2026-12-22",
     "parts":[{"userId":"00000000-0000-0000-0000-000000000002","amount":"10000.01"},
              {"userId":"00000000-0000-0000-0000-000000000003","amount":5000}]},
    {"id":"10000000-0000-0000-0000-000000000002","kind":"other","amount":5000,"paidOn":"2026-12-22",
     "parts":[{"userId":"00000000-0000-0000-0000-000000000004","amount":5000}]}]';
  snapshot jsonb;
  invalid jsonb;
begin
  assert jsonb_array_length(public.set_project_extras(pid,payments,'[]'))=3;
  perform public.set_project_extras(pid,payments,'[]');
  assert (select count(*)=3 and sum(amount)=20000.01 from public.project_extras);
  select jsonb_agg(to_jsonb(t)-'project_id') into snapshot from public.project_extras t;
  foreach invalid in array array[
    jsonb_set(payments,'{0,amount}','15000'),
    jsonb_set(payments,'{0,parts,0,amount}','10000.001'),
    jsonb_set(payments,'{0,parts,0,userId}','"00000000-0000-0000-0000-000000000003"'),
    jsonb_set(payments,'{0,parts,0,userId}','"00000000-0000-0000-0000-000000000009"'),
    jsonb_set(payments,'{0,note}','"abort"'), 'null'::jsonb
  ] loop
    begin
      perform public.set_project_extras(pid,invalid,snapshot);
      assert false, 'accepted invalid input';
    exception when raise_exception or check_violation then null; end;
  end loop;
  begin
    perform public.set_project_extras(pid,'[]','[]');
    assert false, 'stale overwrite';
  exception when raise_exception then null; end;
  assert (select jsonb_agg(to_jsonb(t)-'project_id') @> snapshot from public.project_extras t);
  perform set_config('test.uid','00000000-0000-0000-0000-000000000003',true);
  assert (select count(*)=1 and sum(amount)=5000 from public.project_extras);
  begin
    perform public.set_project_extras(pid,'[]',snapshot);
    assert false, 'non-owner write';
  exception when raise_exception then null; end;
  begin
    delete from public.project_extras;
    assert false, 'direct write';
  exception when insufficient_privilege then null; end;
  assert public.my_external_extras()='[{"kind":"agency","amount":5000,"paidOn":"2026-12-22"}]'::jsonb;
  perform set_config('test.uid','00000000-0000-0000-0000-000000000004',true);
  assert (select count(*)=0 from public.projects);
  assert (select count(*)=0 from public.project_extras);
  assert public.my_external_extras()='[{"kind":"other","amount":5000,"paidOn":"2026-12-22"}]'::jsonb;
  perform set_config('test.employee','false',true);
  assert public.my_external_extras()='[]'::jsonb;
  assert (select count(*)=0 from public.project_extras);
  perform set_config('test.uid','00000000-0000-0000-0000-000000000002',true);
  assert public.my_external_extras()='[]'::jsonb;
  perform public.set_project_extras(pid,jsonb_set(payments,'{0,note}','"updated"'),snapshot);
  assert (select count(*)=2 from public.project_extras where note='updated');
  select jsonb_agg(to_jsonb(t)-'project_id') into snapshot from public.project_extras t;
  perform public.set_project_extras(pid,'[]',snapshot);
  perform public.set_project_extras(pid,'[]',snapshot);
  assert (select count(*)=0 from public.project_extras);
  assert (select paid_amount=70000 from public.projects where id=pid);
end $$;
