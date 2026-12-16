-- Salon TV: agents (resellers) with points.
-- An agent signs in with a username and password, buys points from the admin (or from the agent above him),
-- and spends them to activate new devices or extend licenses. Agents can create sub-agents and pass points down.
-- Run once in Supabase → SQL Editor. Safe to run again.

create extension if not exists pgcrypto with schema extensions;

create table if not exists public.agents (
  id           bigserial primary key,
  username     text not null unique check (username ~ '^[a-z0-9_.-]{3,30}$'),
  pass_hash    text not null,
  name         text,
  phone        text,
  parent_id    bigint references public.agents(id) on delete restrict,
  points       int  not null default 0 check (points >= 0),
  active       boolean not null default true,
  fails        int not null default 0,
  locked_until timestamptz,
  created_at   timestamptz not null default now()
);

create table if not exists public.agent_sessions (
  token      text primary key,
  agent_id   bigint not null references public.agents(id) on delete cascade,
  expires_at timestamptz not null
);

create table if not exists public.points_log (
  id          bigserial primary key,
  at          timestamptz not null default now(),
  agent_id    bigint not null references public.agents(id) on delete cascade,
  delta       int not null,
  balance     int not null,
  kind        text not null,      -- admin | transfer_in | transfer_out | activate | extend
  device_id   text,
  months      int,
  other_agent bigint,
  note        text,
  by_admin    text
);
create index if not exists points_log_agent on public.points_log(agent_id, at desc);

alter table public.devices add column if not exists agent_id bigint references public.agents(id) on delete set null;
-- What the app reports about itself (language, free-channel lists, version), and settings pushed to it from the panel.
alter table public.devices add column if not exists app_settings jsonb;
alter table public.devices add column if not exists remote_settings jsonb;

-- Tables are reached only through the functions below; the admin may read them directly.
alter table public.agents enable row level security;
alter table public.agent_sessions enable row level security;
alter table public.points_log enable row level security;
drop policy if exists admin_read_agents on public.agents;
create policy admin_read_agents on public.agents for select to authenticated
  using (exists (select 1 from public.admins a where a.email = auth.jwt()->>'email'));
drop policy if exists admin_read_log on public.points_log;
create policy admin_read_log on public.points_log for select to authenticated
  using (exists (select 1 from public.admins a where a.email = auth.jwt()->>'email'));
revoke all on public.agents, public.agent_sessions, public.points_log from anon, authenticated;
grant select on public.agents, public.points_log to authenticated;

-- Price list: months → points, and the point packages agents buy (points → USD).
insert into public.app_config(key, value) values
  ('plans', '1:1,3:3,6:6,12:10'),
  ('packs', '1:5,3:15,6:20,10:35')
on conflict (key) do nothing;

-- ---------- helpers ----------
create or replace function public._is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.admins a where a.email = auth.jwt()->>'email')
$$;

create or replace function public._need_admin() returns text
language plpgsql stable security definer set search_path = public as $$
begin
  if not public._is_admin() then raise exception 'not_admin' using errcode = '42501'; end if;
  return auth.jwt()->>'email';
end $$;

-- The signed-in agent for a session token (also refused when he or anyone above him is disabled).
create or replace function public._agent(p_token text) returns public.agents
language plpgsql security definer set search_path = public as $$
declare a public.agents;
begin
  select ag.* into a from public.agent_sessions s join public.agents ag on ag.id = s.agent_id
   where s.token = p_token and s.expires_at > now();
  if not found then raise exception 'session' using errcode = '28000'; end if;
  if exists (
    with recursive up as (select id, parent_id, active from public.agents where id = a.id
      union all select g.id, g.parent_id, g.active from public.agents g join up on g.id = up.parent_id)
    select 1 from up where not active) then
    raise exception 'disabled' using errcode = '28000';
  end if;
  return a;
end $$;

-- Is agent p_id inside the tree that starts at p_root (the root included)?
create or replace function public._in_tree(p_root bigint, p_id bigint) returns boolean
language sql stable security definer set search_path = public as $$
  with recursive up as (select id, parent_id from public.agents where id = p_id
    union all select g.id, g.parent_id from public.agents g join up on g.id = up.parent_id)
  select exists (select 1 from up where id = p_root)
$$;

create or replace function public._plan_cost(p_months int) returns int
language plpgsql stable security definer set search_path = public as $$
declare v text; part text; c int;
begin
  select value into v from public.app_config where key = 'plans';
  foreach part in array string_to_array(coalesce(v, '1:1,3:3,6:6,12:10'), ',') loop
    if split_part(part, ':', 1)::int = p_months then c := split_part(part, ':', 2)::int; end if;
  end loop;
  if c is null or c <= 0 then raise exception 'bad_plan' using errcode = '22023'; end if;
  return c;
end $$;

-- Move points and write the history line in one step. Fails (and changes nothing) if the balance would go below 0.
create or replace function public._points(p_agent bigint, p_delta int, p_kind text, p_device text, p_months int,
  p_other bigint, p_note text, p_admin text) returns int
language plpgsql security definer set search_path = public as $$
declare bal int;
begin
  update public.agents set points = points + p_delta where id = p_agent and points + p_delta >= 0 returning points into bal;
  if bal is null then raise exception 'no_points' using errcode = '22023'; end if;
  insert into public.points_log(agent_id, delta, balance, kind, device_id, months, other_agent, note, by_admin)
  values (p_agent, p_delta, bal, p_kind, p_device, p_months, p_other, nullif(trim(p_note), ''), p_admin);
  return bal;
end $$;

create or replace function public._lic_json(d public.devices) returns json
language plpgsql stable security definer set search_path = public as $$
declare td int; lic timestamptz;
begin
  select coalesce((select nullif(value, '')::int from public.app_config where key = 'trial_days'), 14) into td;
  lic := greatest(d.created_at + make_interval(days => td), coalesce(d.licensed_until, '-infinity'::timestamptz));
  return json_build_object('device_id', d.device_id, 'platform', d.platform, 'model', d.model, 'created_at', d.created_at,
    'last_seen', d.last_seen, 'note', d.note, 'active', d.active, 'licensed_until', d.licensed_until, 'lic_until', lic,
    'trial', d.licensed_until is null, 'agent_id', d.agent_id);
end $$;

-- ---------- agent: sign in / out ----------
create or replace function public.agent_login(p_username text, p_password text) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare a public.agents; tok text;
begin
  select * into a from public.agents where username = lower(trim(p_username));
  if not found then return json_build_object('error', 'bad'); end if;
  if a.locked_until is not null and a.locked_until > now() then return json_build_object('error', 'locked'); end if;
  if a.pass_hash <> crypt(p_password, a.pass_hash) then
    -- 5 wrong passwords in a row lock the user for 15 minutes
    update public.agents set
      locked_until = case when fails + 1 >= 5 then now() + interval '15 minutes' end,
      fails = case when fails + 1 >= 5 then 0 else fails + 1 end
     where id = a.id;
    return json_build_object('error', 'bad');
  end if;
  update public.agents set fails = 0, locked_until = null where id = a.id;
  begin perform public._agent_check_active(a.id); exception when others then return json_build_object('error', 'disabled'); end;
  delete from public.agent_sessions where expires_at < now();
  tok := encode(gen_random_bytes(24), 'hex');
  insert into public.agent_sessions(token, agent_id, expires_at) values (tok, a.id, now() + interval '30 days');
  return json_build_object('token', tok, 'username', a.username, 'name', a.name);
end $$;

create or replace function public._agent_check_active(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  if exists (
    with recursive up as (select id, parent_id, active from public.agents where id = p_id
      union all select g.id, g.parent_id, g.active from public.agents g join up on g.id = up.parent_id)
    select 1 from up where not active) then
    raise exception 'disabled';
  end if;
end $$;

create or replace function public.agent_logout(p_token text) returns json
language sql security definer set search_path = public as $$
  delete from public.agent_sessions where token = p_token; select json_build_object('ok', true)
$$;

create or replace function public.agent_password(p_token text, p_old text, p_new text) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare a public.agents := public._agent(p_token);
begin
  if a.pass_hash <> crypt(p_old, a.pass_hash) then return json_build_object('error', 'bad'); end if;
  if length(p_new) < 6 then return json_build_object('error', 'short'); end if;
  update public.agents set pass_hash = crypt(p_new, gen_salt('bf')) where id = a.id;
  delete from public.agent_sessions where agent_id = a.id and token <> p_token;
  return json_build_object('ok', true);
end $$;

-- ---------- agent: what he sees ----------
create or replace function public.agent_me(p_token text) returns json
language plpgsql security definer set search_path = public as $$
declare a public.agents := public._agent(p_token); p public.agents; c json;
begin
  if a.parent_id is not null then select * into p from public.agents where id = a.parent_id; end if;
  select json_object_agg(key, value) into c from public.app_config where key in ('plans', 'packs', 'whatsapp', 'phone');
  return json_build_object('id', a.id, 'username', a.username, 'name', a.name, 'phone', a.phone, 'points', a.points,
    'parent', case when p.id is not null then json_build_object('name', coalesce(p.name, p.username), 'phone', p.phone) end,
    'config', c);
end $$;

-- Devices of this agent and of every sub-agent under him.
create or replace function public.agent_devices(p_token text) returns json
language plpgsql security definer set search_path = public as $$
declare a public.agents := public._agent(p_token);
begin
  return coalesce((
    select json_agg(json_build_object('d', public._lic_json(d), 'owner', coalesce(g.name, g.username), 'mine', d.agent_id = a.id)
                    order by d.last_seen desc nulls last)
      from public.devices d join public.agents g on g.id = d.agent_id
     where public._in_tree(a.id, d.agent_id)), '[]'::json);
end $$;

-- Before activating: can this agent take the device?
create or replace function public.agent_check(p_token text, p_device text) returns json
language plpgsql security definer set search_path = public as $$
declare a public.agents := public._agent(p_token); d public.devices;
begin
  select * into d from public.devices where device_id = trim(p_device);
  if not found then return json_build_object('state', 'not_found'); end if;
  if d.agent_id is not null and public._in_tree(a.id, d.agent_id) then
    return json_build_object('state', 'mine', 'device', public._lic_json(d));
  end if;
  if d.agent_id is not null or d.licensed_until is not null then return json_build_object('state', 'taken'); end if;
  return json_build_object('state', 'free', 'device', json_build_object('device_id', d.device_id, 'model', d.model, 'platform', d.platform, 'created_at', d.created_at));
end $$;

-- Activate a new device (one that belongs to nobody and was never licensed) or extend one in this agent's tree.
create or replace function public.agent_activate(p_token text, p_device text, p_months int, p_note text) returns json
language plpgsql security definer set search_path = public as $$
declare a public.agents := public._agent(p_token); d public.devices; cost int; bal int; kind text; until timestamptz;
begin
  select * into d from public.devices where device_id = trim(p_device) for update;
  if not found then return json_build_object('error', 'not_found'); end if;
  if d.agent_id is not null and public._in_tree(a.id, d.agent_id) then kind := 'extend';
  elsif d.agent_id is null and d.licensed_until is null then kind := 'activate';
  else return json_build_object('error', 'taken'); end if;
  begin cost := public._plan_cost(p_months);
  exception when sqlstate '22023' then return json_build_object('error', 'bad_plan'); end;
  begin bal := public._points(a.id, -cost, kind, d.device_id, p_months, null, p_note, null);
  exception when sqlstate '22023' then return json_build_object('error', 'no_points', 'cost', cost, 'points', a.points); end;
  until := greatest(now(), coalesce(d.licensed_until, now())) + make_interval(months => p_months);
  update public.devices set licensed_until = until, active = true,
    agent_id = case when kind = 'activate' then a.id else agent_id end,
    note = coalesce(nullif(trim(p_note), ''), note)
   where device_id = d.device_id;
  return json_build_object('ok', true, 'kind', kind, 'cost', cost, 'points', bal, 'licensed_until', until);
end $$;

-- Add a new customer: the agent takes a device that belongs to nobody and was never licensed. No points are spent;
-- the device keeps its trial until the agent gives it a period.
create or replace function public.agent_claim(p_token text, p_device text, p_note text) returns json
language plpgsql security definer set search_path = public as $$
declare a public.agents := public._agent(p_token); d public.devices;
begin
  select * into d from public.devices where device_id = trim(p_device) for update;
  if not found then return json_build_object('error', 'not_found'); end if;
  if d.agent_id is not null and public._in_tree(a.id, d.agent_id) then return json_build_object('ok', true, 'already', true); end if;
  if d.agent_id is not null or d.licensed_until is not null then return json_build_object('error', 'taken'); end if;
  update public.devices set agent_id = a.id, note = coalesce(nullif(trim(p_note), ''), note) where device_id = d.device_id;
  return json_build_object('ok', true);
end $$;

create or replace function public.agent_note(p_token text, p_device text, p_note text) returns json
language plpgsql security definer set search_path = public as $$
declare a public.agents := public._agent(p_token);
begin
  update public.devices set note = nullif(trim(p_note), '') where device_id = p_device and public._in_tree(a.id, agent_id);
  return json_build_object('ok', found);
end $$;

create or replace function public.agent_log(p_token text) returns json
language plpgsql security definer set search_path = public as $$
declare a public.agents := public._agent(p_token);
begin
  return coalesce((select json_agg(x order by x.at desc) from (
    select l.at, l.delta, l.balance, l.kind, l.device_id, l.months, l.note, coalesce(o.name, o.username) as other
      from public.points_log l left join public.agents o on o.id = l.other_agent
     where l.agent_id = a.id order by l.at desc limit 300) x), '[]'::json);
end $$;

-- ---------- agent: sub-agents ----------
create or replace function public.agent_subs(p_token text) returns json
language plpgsql security definer set search_path = public as $$
declare a public.agents := public._agent(p_token);
begin
  return coalesce((select json_agg(json_build_object('id', g.id, 'username', g.username, 'name', g.name, 'phone', g.phone,
      'points', g.points, 'active', g.active, 'created_at', g.created_at,
      'devices', (select count(*) from public.devices d where d.agent_id = g.id),
      'subs', (select count(*) from public.agents s where s.parent_id = g.id)) order by g.created_at)
    from public.agents g where g.parent_id = a.id), '[]'::json);
end $$;

create or replace function public._create_agent(p_username text, p_password text, p_name text, p_phone text, p_parent bigint) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare u text := lower(trim(p_username)); nid bigint;
begin
  if u !~ '^[a-z0-9_.-]{3,30}$' then return json_build_object('error', 'bad_username'); end if;
  if length(coalesce(p_password, '')) < 6 then return json_build_object('error', 'short'); end if;
  if exists (select 1 from public.agents where username = u) then return json_build_object('error', 'taken'); end if;
  insert into public.agents(username, pass_hash, name, phone, parent_id)
  values (u, crypt(p_password, gen_salt('bf')), nullif(trim(p_name), ''), nullif(trim(p_phone), ''), p_parent) returning id into nid;
  return json_build_object('ok', true, 'id', nid);
end $$;

create or replace function public.agent_sub_create(p_token text, p_username text, p_password text, p_name text, p_phone text) returns json
language plpgsql security definer set search_path = public as $$
declare a public.agents := public._agent(p_token);
begin
  return public._create_agent(p_username, p_password, p_name, p_phone, a.id);
end $$;

-- Give points to a direct sub-agent (p_points > 0) or take unused points back (p_points < 0).
create or replace function public.agent_sub_points(p_token text, p_sub bigint, p_points int, p_note text) returns json
language plpgsql security definer set search_path = public as $$
declare a public.agents := public._agent(p_token); s public.agents; mine int;
begin
  select * into s from public.agents where id = p_sub and parent_id = a.id for update;
  if not found then return json_build_object('error', 'not_yours'); end if;
  if p_points = 0 then return json_build_object('error', 'zero'); end if;
  begin
    if p_points > 0 then
      mine := public._points(a.id, -p_points, 'transfer_out', null, null, s.id, p_note, null);
      perform public._points(s.id, p_points, 'transfer_in', null, null, a.id, p_note, null);
    else
      perform public._points(s.id, p_points, 'transfer_out', null, null, a.id, p_note, null);
      mine := public._points(a.id, -p_points, 'transfer_in', null, null, s.id, p_note, null);
    end if;
  exception when sqlstate '22023' then return json_build_object('error', 'no_points'); end;
  return json_build_object('ok', true, 'points', mine);
end $$;

create or replace function public.agent_sub_update(p_token text, p_sub bigint, p_active boolean, p_password text, p_name text, p_phone text) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare a public.agents := public._agent(p_token);
begin
  if not exists (select 1 from public.agents where id = p_sub and parent_id = a.id) then return json_build_object('error', 'not_yours'); end if;
  if p_password is not null and p_password <> '' and length(p_password) < 6 then return json_build_object('error', 'short'); end if;
  update public.agents set active = coalesce(p_active, active), name = nullif(trim(p_name), ''), phone = nullif(trim(p_phone), ''),
    pass_hash = case when coalesce(p_password, '') <> '' then crypt(p_password, gen_salt('bf')) else pass_hash end
   where id = p_sub;
  if coalesce(p_password, '') <> '' or p_active = false then delete from public.agent_sessions where agent_id = p_sub; end if;
  return json_build_object('ok', true);
end $$;

-- ---------- admin ----------
create or replace function public.admin_agents() returns json
language plpgsql security definer set search_path = public as $$
begin
  perform public._need_admin();
  return coalesce((select json_agg(json_build_object('id', g.id, 'username', g.username, 'name', g.name, 'phone', g.phone,
      'points', g.points, 'active', g.active, 'parent_id', g.parent_id, 'created_at', g.created_at,
      'devices', (select count(*) from public.devices d where d.agent_id = g.id)) order by g.created_at)
    from public.agents g), '[]'::json);
end $$;

create or replace function public.admin_agent_create(p_username text, p_password text, p_name text, p_phone text, p_parent bigint) returns json
language plpgsql security definer set search_path = public as $$
begin
  perform public._need_admin();
  return public._create_agent(p_username, p_password, p_name, p_phone, p_parent);
end $$;

create or replace function public.admin_agent_update(p_id bigint, p_active boolean, p_password text, p_name text, p_phone text) returns json
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform public._need_admin();
  if p_password is not null and p_password <> '' and length(p_password) < 6 then return json_build_object('error', 'short'); end if;
  update public.agents set active = coalesce(p_active, active), name = nullif(trim(p_name), ''), phone = nullif(trim(p_phone), ''),
    pass_hash = case when coalesce(p_password, '') <> '' then crypt(p_password, gen_salt('bf')) else pass_hash end,
    fails = 0, locked_until = null
   where id = p_id;
  if coalesce(p_password, '') <> '' or p_active = false then delete from public.agent_sessions where agent_id = p_id; end if;
  return json_build_object('ok', found);
end $$;

create or replace function public.admin_points(p_id bigint, p_points int, p_note text) returns json
language plpgsql security definer set search_path = public as $$
declare who text := public._need_admin(); bal int;
begin
  if p_points = 0 then return json_build_object('error', 'zero'); end if;
  begin bal := public._points(p_id, p_points, 'admin', null, null, null, p_note, who);
  exception when sqlstate '22023' then return json_build_object('error', 'no_points'); end;
  return json_build_object('ok', true, 'points', bal);
end $$;

create or replace function public.admin_agent_log(p_id bigint) returns json
language plpgsql security definer set search_path = public as $$
begin
  perform public._need_admin();
  return coalesce((select json_agg(x order by x.at desc) from (
    select l.at, l.delta, l.balance, l.kind, l.device_id, l.months, l.note, l.by_admin, coalesce(o.name, o.username) as other
      from public.points_log l left join public.agents o on o.id = l.other_agent
     where l.agent_id = p_id order by l.at desc limit 300) x), '[]'::json);
end $$;

-- ---------- the app: a device that belongs to an agent shows that agent's phone on the lock screen ----------
create or replace function public.device_hello(p_id text, p_secret text, p_platform text, p_model text, p_ver text)
returns json language plpgsql security definer set search_path = public as $$
declare
  d public.devices; td int; lic timestamptz; locked boolean; cfg json; g public.agents;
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
  if d.agent_id is not null then select * into g from public.agents where id = d.agent_id; end if;
  if g.id is not null and g.phone is not null then
    cfg := json_build_object('contact_text', 'לחידוש המנוי פנו אל ' || coalesce(g.name, g.username) || ' ומסרו את מזהה המכשיר.',
                             'whatsapp', g.phone, 'phone', g.phone);
  else
    select json_object_agg(key, value) into cfg from public.app_config where key in ('contact_text', 'whatsapp', 'phone');
  end if;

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
    'expires_at', d.expires_at,
    'settings', d.remote_settings
  );
end $$;

-- The app reports its current settings, so the agent / admin sees them.
create or replace function public.device_report_settings(p_id text, p_secret text, p_settings json) returns json
language plpgsql security definer set search_path = public as $$
begin
  update public.devices set app_settings = p_settings::jsonb where device_id = p_id and secret = p_secret;
  return json_build_object('ok', found);
end $$;

-- ---------- agent: manage one customer's device (helping the customer, with the customer's own account) ----------
create or replace function public.agent_device_get(p_token text, p_device text) returns json
language plpgsql security definer set search_path = public as $$
declare a public.agents := public._agent(p_token); d public.devices;
begin
  select * into d from public.devices where device_id = p_device and public._in_tree(a.id, agent_id);
  if not found then return json_build_object('error', 'not_yours'); end if;
  return json_build_object('d', public._lic_json(d), 'server', d.server, 'username', d.username, 'password', d.password,
    'app_version', d.app_version, 'app_settings', d.app_settings, 'remote_settings', d.remote_settings);
end $$;

create or replace function public.agent_device_save(p_token text, p_device text, p_note text,
  p_server text, p_username text, p_password text, p_lang text, p_open text[]) returns json
language plpgsql security definer set search_path = public as $$
declare a public.agents := public._agent(p_token); rs jsonb;
begin
  if not exists (select 1 from public.devices where device_id = p_device and public._in_tree(a.id, agent_id)) then
    return json_build_object('error', 'not_yours');
  end if;
  if p_lang is not null and p_lang not in ('he', 'ar', 'en') then return json_build_object('error', 'bad_lang'); end if;
  rs := jsonb_strip_nulls(jsonb_build_object('lang', p_lang, 'open', to_jsonb(p_open), 'at', extract(epoch from now()) * 1000, 'by', a.username));
  update public.devices set
    note = nullif(trim(p_note), ''),
    server = nullif(trim(regexp_replace(coalesce(p_server, ''), '/+$', '')), ''),
    username = nullif(trim(p_username), ''),
    password = nullif(p_password, ''),
    expires_at = case when nullif(trim(coalesce(p_server, '')), '') is null then null else expires_at end,
    remote_settings = rs
   where device_id = p_device;
  return json_build_object('ok', true);
end $$;

-- Who may call what: agents come in with the public key (anon) plus their session token; the admin is signed in.
do $$
declare f text;
begin
  foreach f in array array[
    'agent_login(text,text)', 'agent_logout(text)', 'agent_password(text,text,text)', 'agent_me(text)', 'agent_devices(text)',
    'agent_check(text,text)', 'agent_claim(text,text,text)', 'agent_activate(text,text,int,text)', 'agent_note(text,text,text)', 'agent_log(text)',
    'agent_subs(text)', 'agent_sub_create(text,text,text,text,text)', 'agent_sub_points(text,bigint,int,text)',
    'agent_sub_update(text,bigint,boolean,text,text,text)', 'agent_device_get(text,text)',
    'agent_device_save(text,text,text,text,text,text,text,text[])', 'device_report_settings(text,text,json)'] loop
    execute format('revoke all on function public.%s from public', f);
    execute format('grant execute on function public.%s to anon, authenticated', f);
  end loop;
  foreach f in array array[
    'admin_agents()', 'admin_agent_create(text,text,text,text,bigint)', 'admin_agent_update(bigint,boolean,text,text,text)',
    'admin_points(bigint,int,text)', 'admin_agent_log(bigint)'] loop
    execute format('revoke all on function public.%s from public', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
  foreach f in array array[
    '_is_admin()', '_need_admin()', '_agent(text)', '_in_tree(bigint,bigint)', '_plan_cost(int)',
    '_points(bigint,int,text,text,int,bigint,text,text)', '_lic_json(public.devices)', '_agent_check_active(bigint)',
    '_create_agent(text,text,text,text,bigint)'] loop
    execute format('revoke all on function public.%s from public, anon, authenticated', f);
  end loop;
end $$;
grant execute on function public.device_hello(text, text, text, text, text) to anon, authenticated;
