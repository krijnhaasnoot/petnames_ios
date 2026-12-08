-- 006_apps_live.sql
-- Petnames in Krijns "Apps Live" (iPhone-app, /kijk/ en het Claude-dashboard), 2026-12-08.
-- Twee functies, net als bij Sudayku en GTM:
--   apps_live_dashboard(p_key)  stand van nu: tegels, wie er was, wat er gebeurde, gebruikers per uur
--   apps_live_active(p_key)     actieve gebruikers per dag (30 dagen) en per maand, voor de startpagina
--
-- "Actief" = een naam geswipet (like of weg). Openen zonder te swipen bewaart Petnames niet.
-- Een match = een naam die twee mensen in hetzelfde huishouden liketen (zoals de view household_matches);
-- het moment van de match is de like van de tweede persoon.
--
-- Afgeschermd met een geheime sleutel die alleen op de Apps Live-server staat (Vercel-env
-- PETNAMES_LIVE_KEY, lokaal ~/.appslive/petnames.key); hier staat alleen de sha256 ervan.
-- Zonder de juiste sleutel: een fout, geen data. Alleen-lezen: de functies veranderen niets.

create or replace function public.apps_live_dashboard(p_key text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $fn$
declare
  v_result jsonb;
begin
  if p_key is null
     or encode(sha256(convert_to(p_key, 'UTF8')), 'hex') <> 'd7a32e336a66f76d27d21a6d276b8b8414060c26d23874e9b131fd5e8bf9a4c8' then
    raise exception 'geen toegang' using errcode = '42501';
  end if;

  with k as (
    select (date_trunc('day', now() at time zone 'Europe/Amsterdam') at time zone 'Europe/Amsterdam') as vandaag
  ), sw as (
    select user_id, household_id, name_id, decision, created_at as at
      from swipes where created_at > now() - interval '8 days 1 hour'
  ), eerste_like as (
    -- per huishouden, naam en persoon de eerste like; de tweede persoon maakt de match
    select household_id, name_id, user_id, min(created_at) as at
      from swipes where decision = 'like'
     group by household_id, name_id, user_id
  ), matches as (
    select household_id, name_id, at from (
      select e.*, row_number() over (partition by household_id, name_id order by at) as nr from eerste_like e
    ) x where nr = 2
  ), leden as (
    select household_id, count(*)::int as n, min(created_at) as eerste
      from profiles where household_id is not null group by household_id
  ), samen as (
    -- het moment dat een huishouden zijn tweede lid kreeg
    select household_id, created_at as at from (
      select household_id, created_at, row_number() over (partition by household_id order by created_at) as nr
        from profiles where household_id is not null
    ) x where nr = 2
  )
  select jsonb_build_object(
    'gemeten_om', to_char(now() at time zone 'Europe/Amsterdam', 'YYYY-MM-DD"T"HH24:MI:SS'),
    'nu', (select count(distinct user_id) from sw where at > now() - interval '5 minutes')::int,
    'laatste_30_min', (select count(distinct user_id) from sw where at > now() - interval '30 minutes')::int,
    'vandaag', (select jsonb_build_object(
        'gebruikers', (select count(distinct user_id) from sw where at >= k.vandaag)::int,
        'swipes', (select count(*) from sw where at >= k.vandaag)::int,
        'likes', (select count(*) from sw where at >= k.vandaag and decision = 'like')::int,
        'matches', (select count(*) from matches where at >= k.vandaag)::int,
        'nieuw', (select count(*) from profiles where created_at >= k.vandaag)::int,
        'samen', (select count(*) from samen where at >= k.vandaag)::int
      ) from k),
    'week', jsonb_build_object(
        'gebruikers', (select count(distinct user_id) from sw where at > now() - interval '7 days')::int,
        'swipes', (select count(*) from sw where at > now() - interval '7 days')::int,
        'matches', (select count(*) from matches where at > now() - interval '7 days')::int,
        'nieuw', (select count(*) from profiles where created_at > now() - interval '7 days')::int,
        'samen', (select count(*) from samen where at > now() - interval '7 days')::int
      ),
    'totaal', jsonb_build_object(
        'gebruikers', (select count(*) from profiles)::int,
        'huishoudens_samen', (select count(*) from leden where n >= 2)::int,
        'matches', (select count(*) from matches)::int
      ),
    'online', coalesce((select jsonb_agg(to_jsonb(t) order by t.seconden_geleden) from (
      -- Wie de laatste 24 uur swipete (Petnames is klein: een halfuur is bijna altijd leeg).
      select left(md5(p.id::text), 10) as sleutel,
             coalesce(nullif(trim(p.display_name), ''), 'Gebruiker') as speler,
             case when p.push_token ~ '^[0-9a-fA-F]{64}$' or p.push_token ~ '^[0-9a-fA-F]{160}$' then 'iPhone'
                  when p.push_token like '%:%' then 'Android' else '' end as toestel,
             coalesce(l.n, 1) as huishouden,
             count(*)::int as swipes,
             count(*) filter (where s.decision = 'like')::int as likes,
             (select count(*) from matches m where m.household_id = p.household_id and m.at > now() - interval '1 day')::int as matches,
             to_char(min(s.at) at time zone 'Europe/Amsterdam', 'HH24:MI') as sinds,
             extract(epoch from now() - max(s.at))::int as seconden_geleden,
             (p.created_at > now() - interval '1 day') as nieuw
        from sw s
        join profiles p on p.id = s.user_id
        left join leden l on l.household_id = p.household_id
       where s.at > now() - interval '1 day'
       group by p.id, l.n
       order by max(s.at) desc
       limit 50
    ) t), '[]'::jsonb),
    'feed', coalesce((select jsonb_agg(to_jsonb(t) order by t.tijd desc) from (
      -- De laatste 30 gebeurtenissen van de afgelopen 24 uur. Swipes per persoon per uur samengevat.
      with ev as (
        select s.user_id, null::uuid as household_id, max(s.at) as at,
               'swipete ' || count(*) || case when count(*) = 1 then ' naam' else ' namen' end
                 || ' (' || count(*) filter (where s.decision = 'like') || ' '
                 || case when count(*) filter (where s.decision = 'like') = 1 then 'like' else 'likes' end || ')' as wat,
               'start' as soort
          from sw s where s.at > now() - interval '1 day'
         group by s.user_id, date_trunc('hour', s.at)
        union all
        select null, m.household_id, m.at, 'match: ' || n.name, 'score'
          from matches m join names n on n.id = m.name_id where m.at > now() - interval '1 day'
        union all
        select p.id, null, p.created_at, 'installeerde de app', 'nieuw'
          from profiles p where p.created_at > now() - interval '1 day'
        union all
        select null, s.household_id, s.at, 'huishouden compleet: tweede persoon erbij', 'af'
          from samen s where s.at > now() - interval '1 day'
      ), top as (
        select * from ev order by at desc limit 30
      )
      select to_char(t.at at time zone 'Europe/Amsterdam', 'YYYY-MM-DD"T"HH24:MI:SS') as tijd,
             coalesce(nullif(trim(p.display_name), ''),
                      (select string_agg(x.naam, ' & ' order by x.created_at)
                              || case when (select count(*) from profiles h2 where h2.household_id = t.household_id) > 2
                                      then ' +' || ((select count(*) from profiles h2 where h2.household_id = t.household_id) - 2) else '' end
                         from (select coalesce(nullif(trim(h.display_name), ''), 'iemand') as naam, h.created_at
                                 from profiles h where h.household_id = t.household_id order by h.created_at limit 2) x),
                      case when t.user_id is null then 'Huishouden' else 'Gebruiker' end) as speler,
             t.wat, t.soort
        from top t left join profiles p on p.id = t.user_id
    ) t), '[]'::jsonb),
    'per_uur', coalesce((select jsonb_agg(to_jsonb(t) order by t.hour) from (
      -- Per uur over de laatste 24 uur: hoeveel mensen swipeten en hoeveel er nieuw waren, naast een week eerder.
      with vakken as (
        select generate_series(date_trunc('hour', now()) - interval '23 hours', date_trunc('hour', now()), interval '1 hour') as van
      )
      select to_char(v.van at time zone 'Europe/Amsterdam', 'YYYY-MM-DD"T"HH24:MI:SS') as hour,
             (select count(distinct s.user_id) from sw s where s.at >= v.van and s.at < v.van + interval '1 hour')::int as users,
             (select count(distinct s.user_id) from sw s where s.at >= v.van - interval '7 days' and s.at < v.van - interval '7 days' + interval '1 hour')::int as prev_users,
             (select count(*) from profiles p where p.created_at >= v.van and p.created_at < v.van + interval '1 hour')::int as new
        from vakken v
    ) t), '[]'::jsonb)
  ) into v_result;

  return v_result;
end;
$fn$;

revoke all on function public.apps_live_dashboard(text) from public;
grant execute on function public.apps_live_dashboard(text) to anon, authenticated;


create or replace function public.apps_live_active(p_key text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $fn$
declare
  v_result jsonb;
begin
  if p_key is null
     or encode(sha256(convert_to(p_key, 'UTF8')), 'hex') <> 'd7a32e336a66f76d27d21a6d276b8b8414060c26d23874e9b131fd5e8bf9a4c8' then
    raise exception 'geen toegang' using errcode = '42501';
  end if;

  with k as (
    select (now() at time zone 'Europe/Amsterdam')::date as vandaag
  ), echt as (
    select distinct s.user_id, (s.created_at at time zone 'Europe/Amsterdam')::date as d
      from swipes s, k
     where s.created_at >= (date_trunc('month', k.vandaag::timestamp) - interval '11 months') at time zone 'Europe/Amsterdam'
  )
  select jsonb_build_object(
    'dagen', (
      select jsonb_agg(jsonb_build_object(
               'datum', to_char(g, 'YYYY-MM-DD'),
               'actief', (select count(*) from echt e where e.d = g::date)::int) order by g)
        from k, generate_series((k.vandaag - 29)::timestamp, k.vandaag::timestamp, interval '1 day') g),
    'maanden', coalesce((
      select jsonb_agg(jsonb_build_object(
               'maand', to_char(m, 'YYYY-MM'),
               'actief', (select count(distinct e.user_id) from echt e where date_trunc('month', e.d::timestamp) = m)::int) order by m)
        from k, generate_series(
               greatest(date_trunc('month', k.vandaag::timestamp) - interval '11 months',
                        coalesce((select date_trunc('month', min(d)::timestamp) from echt), date_trunc('month', k.vandaag::timestamp))),
               date_trunc('month', k.vandaag::timestamp), interval '1 month') m), '[]'::jsonb),
    'actief_30', (select count(distinct e.user_id) from echt e, k where e.d > k.vandaag - 30)::int,
    'actief_7', (select count(distinct e.user_id) from echt e, k where e.d > k.vandaag - 7)::int,
    'gemeten_om', to_char(now() at time zone 'Europe/Amsterdam', 'YYYY-MM-DD"T"HH24:MI:SS')
  ) into v_result;

  return v_result;
end;
$fn$;

revoke all on function public.apps_live_active(text) from public;
grant execute on function public.apps_live_active(text) to anon, authenticated;
