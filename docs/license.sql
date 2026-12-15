-- Salon TV: 14-day trial + app license + contact settings
alter table public.devices add column if not exists licensed_until timestamptz;

create table if not exists public.app_config (key text primary key, value text);
alter table public.app_config enable row level security;
drop policy if exists admin_config on public.app_config;
create policy admin_config on public.app_config for all to authenticated
  using (exists (select 1 from public.admins a where a.email = auth.jwt()->>'email'))
  with check (exists (select 1 from public.admins a where a.email = auth.jwt()->>'email'));
grant select, insert, update, delete on public.app_config to authenticated;

insert into public.app_config(key, value) values
  ('trial_days', '14'),
  ('contact_text', 'כדי להמשיך להשתמש באפליקציה צרו איתנו קשר ומסרו את מזהה המכשיר.'),
  ('whatsapp', ''),
  ('phone', '')
on conflict (key) do nothing;

create or replace function public.device_hello(p_id text, p_secret text, p_platform text, p_model text, p_ver text)
returns json language plpgsql security definer set search_path = public as $$
declare
  d public.devices; td int; lic timestamptz; locked boolean; cfg json;
begin
  select * into d from public.devices where device_id = p_id;
  if not found then
    insert into public.devices(device_id, secret, platform, model, app_version, last_seen)
    values (p_id, p_secret, p_platform, p_model, p_ver, now()) returning * into d;
  elsif d.secret is not null and d.secret <> p_secret then
    return json_build_object('error', 'id_taken');
  else
    update public.devices set secret = p_secret, last_seen = now(),
      platform = p_platform, model = p_model, app_version = p_ver
    where device_id = p_id returning * into d;
  end if;

  select coalesce((select nullif(value, '')::int from public.app_config where key = 'trial_days'), 14) into td;
  lic := greatest(d.created_at + make_interval(days => td), coalesce(d.licensed_until, '-infinity'::timestamptz));
  locked := (not d.active) or lic < now();
  select json_object_agg(key, value) into cfg from public.app_config where key in ('contact_text', 'whatsapp', 'phone');

  return json_build_object(
    'locked', locked,
    'active', d.active,
    'lic_until', lic,
    'trial', d.licensed_until is null or d.licensed_until <= d.created_at + make_interval(days => td),
    'now', now(),
    'contact', cfg,
    'server',   case when not locked and d.server is not null and (d.expires_at is null or d.expires_at > now()) then d.server end,
    'username', case when not locked then d.username end,
    'password', case when not locked then d.password end,
    'expires_at', d.expires_at
  );
end $$;
revoke all on function public.device_hello(text, text, text, text, text) from public;
grant execute on function public.device_hello(text, text, text, text, text) to anon, authenticated;

-- An account typed on the device itself is written back here, so the control panel shows it and can edit it.
create or replace function public.device_set_account(p_id text, p_secret text, p_server text, p_username text, p_password text)
returns json language plpgsql security definer set search_path = public as $$
declare d public.devices;
begin
  select * into d from public.devices where device_id = p_id;
  if not found or d.secret is distinct from p_secret then
    return json_build_object('error', 'denied');
  end if;
  update public.devices set
    server   = nullif(trim(p_server), ''),
    username = nullif(p_username, ''),
    password = nullif(p_password, ''),
    last_seen = now()
  where device_id = p_id;
  return json_build_object('ok', true);
end $$;
revoke all on function public.device_set_account(text, text, text, text, text) from public;
grant execute on function public.device_set_account(text, text, text, text, text) to anon, authenticated;
