-- Where are you on my Christmas tree? Supabase setup v3
-- Usage: Supabase project -> SQL Editor -> New query -> paste all -> Run
-- Idempotent: safe to run on a v2 database; also bootstraps a fresh project.
-- ============================================================
-- v3 changes (work with v3 index.html):
-- 1. RANKED SLOTS: top x1, front x2, bottom x4, box unlimited.
--    Zone is decided by rank (score desc, time asc), not raw score.
--    Being pushed down creates a battle report; the victim gets ONE revenge retry.
-- 2. ANONYMOUS BALLS: owner may guess (3 attempts per ball) or wait for Christmas Eve reveal.
-- 3. ADVENT CALENDAR: owner hangs one box per day (Dec 13-24), openable on that day only.
-- 4. WISH STARS: wish after quiz, locked until Christmas Eve, owner may respond afterwards.
-- 5. FOREST: hanging on a friend's tree links the two trees; forest view shows 2-hop graph.
-- 6. ADMIN KEY: created with the tree, required for owner-only actions (advent, wish reply).
-- Key times (Asia/Shanghai): REVEAL = 2026-12-24 20:00, SETTLE = 2026-12-25 00:00.
-- ============================================================

-- ============ 0) base tables (fresh install; skipped if v2 already ran) ============
create table if not exists public.trees (
  code text primary key,
  quiz jsonb not null,
  created_at timestamptz not null default now()
);

create table if not exists public.scores (
  id bigint generated always as identity primary key,
  tree_code text not null references public.trees(code) on delete cascade,
  name text not null,
  score integer not null,
  zone text not null,
  answers jsonb not null,
  at bigint not null,
  created_at timestamptz not null default now()
);

alter table public.trees enable row level security;
alter table public.scores enable row level security;

drop policy if exists "trees read" on public.trees;
drop policy if exists "trees insert" on public.trees;
create policy "trees insert" on public.trees for insert with check (true);
drop policy if exists "scores read" on public.scores;
drop policy if exists "scores insert" on public.scores;

create or replace function public.get_tree(p_code text)
returns json language sql security definer set search_path = public as $$
  select quiz::json from public.trees where code = p_code limit 1;
$$;

-- ============ 1) migrate old tables ============
alter table public.trees add column if not exists admin_key text;
alter table public.scores add column if not exists is_anon boolean not null default false;
alter table public.scores add column if not exists revealed boolean not null default false;
alter table public.scores add column if not exists revenge_used boolean not null default false;

-- dedupe old scores: keep highest score (then latest id) per (tree_code, name)
delete from public.scores a where exists (
  select 1 from public.scores b
  where b.tree_code = a.tree_code and b.name = a.name
    and (b.score > a.score or (b.score = a.score and b.id > a.id))
);
create unique index if not exists scores_tree_name_uniq on public.scores(tree_code, name);

-- ============ 2) new tables ============
create table if not exists public.wishes (
  id bigint generated always as identity primary key,
  tree_code text not null references public.trees(code) on delete cascade,
  name text not null,
  wish text not null,
  response text,
  at bigint not null,
  created_at timestamptz not null default now(),
  unique (tree_code, name)
);

create table if not exists public.battles (
  id bigint generated always as identity primary key,
  tree_code text not null references public.trees(code) on delete cascade,
  name text not null,
  from_zone text not null,
  to_zone text not null,
  by_name text not null,
  at bigint not null,
  created_at timestamptz not null default now()
);

create table if not exists public.advent (
  id bigint generated always as identity primary key,
  tree_code text not null references public.trees(code) on delete cascade,
  day integer not null check (day between 1 and 24),
  title text not null,
  body text not null,
  img text,
  created_at timestamptz not null default now(),
  unique (tree_code, day)
);

create table if not exists public.links (
  id bigint generated always as identity primary key,
  from_code text not null references public.trees(code) on delete cascade,
  to_code text not null references public.trees(code) on delete cascade,
  at bigint not null,
  created_at timestamptz not null default now(),
  unique (from_code, to_code)
);

create table if not exists public.guesses (
  id bigint generated always as identity primary key,
  tree_code text not null references public.trees(code) on delete cascade,
  score_id bigint not null references public.scores(id) on delete cascade,
  guess text not null,
  ok boolean not null default false,
  at bigint not null,
  created_at timestamptz not null default now()
);

alter table public.wishes enable row level security;
alter table public.battles enable row level security;
alter table public.advent enable row level security;
alter table public.links enable row level security;
alter table public.guesses enable row level security;
-- no policies on any of them = anonymous roles cannot read/write directly

-- ============ 3) helper: time gates ============
create or replace function public.reveal_time() returns timestamptz
language sql immutable as $$ select '2026-12-24 20:00:00+08'::timestamptz $$;

create or replace function public.settle_time() returns timestamptz
language sql immutable as $$ select '2026-12-25 00:00:00+08'::timestamptz $$;

-- ============ 4) ranking: re_rank returns list of zone changes ============
create or replace function public.re_rank(p_tree_code text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  r record;
  v_i int;
  v_zone text;
  v_changes jsonb := '[]'::jsonb;
  v_cap int[] := array[1, 2, 4, 2147483647];      -- top, front, bottom, box
  v_zones text[] := array['top', 'front', 'bottom', 'box'];
  v_used int[] := array[0, 0, 0, 0];
  v_total int;
  v_top int; v_front int; v_bottom int;
begin
  -- 阈值按题目总数比例（≥90% top / ≥70% front / ≥50% bottom），兼容 3-10 题
  select case
      when jsonb_typeof(quiz->'c') = 'array' and jsonb_array_length(quiz->'c') > 0 then jsonb_array_length(quiz->'c')
      when jsonb_typeof(quiz->'q') = 'array' and jsonb_array_length(quiz->'q') > 0 then jsonb_array_length(quiz->'q')
      else 10 end
    into v_total
    from public.trees where code = p_tree_code;
  v_total := greatest(coalesce(v_total, 10), 1);
  v_top := greatest(1, ceil(v_total * 0.9)::int);
  v_front := greatest(1, ceil(v_total * 0.7)::int);
  v_bottom := greatest(1, ceil(v_total * 0.5)::int);
  for r in
    select id, name, score, zone from public.scores
    where tree_code = p_tree_code
    order by score desc, at asc
  loop
    v_i := case when r.score >= v_top then 1 when r.score >= v_front then 2 when r.score >= v_bottom then 3 else 4 end;
    v_zone := null;
    while v_i <= 4 loop
      if v_used[v_i] < v_cap[v_i] then
        v_used[v_i] := v_used[v_i] + 1;
        v_zone := v_zones[v_i];
        exit;
      end if;
      v_i := v_i + 1;
    end loop;
    if r.zone is distinct from v_zone then
      v_changes := v_changes || jsonb_build_object('name', r.name, 'from', r.zone, 'to', v_zone);
      update public.scores set zone = v_zone where id = r.id;
    end if;
  end loop;
  return v_changes;
end;
$$;

-- ============ 5) submit score (with anon flag + forest link + battle reports) ============
create or replace function public.submit_score(
  p_tree_code text,
  p_name text,
  p_answers jsonb,
  p_is_anon boolean default false,
  p_at bigint default null,
  p_my_code text default null
) returns json language plpgsql security definer set search_path = public as $$
declare
  v_quiz jsonb;
  v_name text;
  v_score integer := 0;
  v_total integer := 0;
  v_zone text;
  v_changes jsonb;
  v_change jsonb;
  v_at bigint;
begin
  if now() >= public.settle_time() then
    raise exception 'christmas settled';
  end if;
  v_name := left(btrim(regexp_replace(coalesce(p_name, ''), '[\r\n\t]', ' ', 'g')), 12);
  if v_name = '' then raise exception 'invalid name'; end if;
  if p_answers is null or jsonb_typeof(p_answers) <> 'array' then raise exception 'invalid answers'; end if;

  select quiz into v_quiz from public.trees where code = p_tree_code;
  if not found then raise exception 'tree not found'; end if;

  if jsonb_typeof(v_quiz->'c') = 'array' and jsonb_array_length(v_quiz->'c') > 0 then
    select count(*) into v_score from jsonb_array_elements(v_quiz->'c') with ordinality as t(elem, idx)
      where (elem->>2)::int = (p_answers->>((idx - 1)::int))::int;
    v_total := jsonb_array_length(v_quiz->'c');
  elsif jsonb_typeof(v_quiz->'q') = 'array' and jsonb_array_length(v_quiz->'q') > 0 then
    select count(*) into v_score from jsonb_array_elements(v_quiz->'q') with ordinality as t(elem, idx)
      where (elem->>1)::int = (p_answers->>((idx - 1)::int))::int;
    v_total := jsonb_array_length(v_quiz->'q');
  else
    raise exception 'bad quiz';
  end if;

  v_at := coalesce(p_at, (extract(epoch from now()) * 1000)::bigint);

  insert into public.scores(tree_code, name, score, zone, answers, at, is_anon)
  values (p_tree_code, v_name, v_score, 'box', p_answers, v_at, coalesce(p_is_anon, false))
  on conflict (tree_code, name) do update
    set score = excluded.score, answers = excluded.answers, at = excluded.at, is_anon = excluded.is_anon;

  v_changes := public.re_rank(p_tree_code);

  -- battle reports for everyone whose slot moved (attributed to the newcomer)
  for v_change in select * from jsonb_array_elements(v_changes) loop
    if (v_change->>'name') <> v_name then
      insert into public.battles(tree_code, name, from_zone, to_zone, by_name, at)
      values (p_tree_code, v_change->>'name', v_change->>'from', v_change->>'to', v_name, v_at);
    end if;
  end loop;

  select zone into v_zone from public.scores where tree_code = p_tree_code and name = v_name;

  -- forest link: visitor has a tree of their own
  if p_my_code is not null and p_my_code <> p_tree_code
     and exists (select 1 from public.trees where code = p_my_code) then
    insert into public.links(from_code, to_code, at) values (p_tree_code, p_my_code, v_at)
    on conflict (from_code, to_code) do nothing;
  end if;

  return json_build_object('score', v_score, 'zone', v_zone, 'total', v_total);
end;
$$;

-- ============ 6) revenge: one retry for anyone pushed down ============
create or replace function public.submit_revenge(
  p_tree_code text,
  p_name text,
  p_answers jsonb,
  p_at bigint default null
) returns json language plpgsql security definer set search_path = public as $$
declare
  v_quiz jsonb;
  v_name text;
  v_score integer := 0;
  v_total integer := 0;
  v_zone text;
  v_changes jsonb;
  v_change jsonb;
  v_at bigint;
begin
  if now() >= public.settle_time() then
    raise exception 'christmas settled';
  end if;
  v_name := left(btrim(regexp_replace(coalesce(p_name, ''), '[\r\n\t]', ' ', 'g')), 12);

  select quiz into v_quiz from public.trees where code = p_tree_code;
  if not found then raise exception 'tree not found'; end if;

  if not exists (select 1 from public.scores where tree_code = p_tree_code and name = v_name) then
    raise exception 'no such ball';
  end if;
  if exists (select 1 from public.scores where tree_code = p_tree_code and name = v_name and revenge_used) then
    raise exception 'revenge already used';
  end if;
  if not exists (select 1 from public.battles where tree_code = p_tree_code and name = v_name) then
    raise exception 'not challenged';
  end if;
  if p_answers is null or jsonb_typeof(p_answers) <> 'array' then raise exception 'invalid answers'; end if;

  if jsonb_typeof(v_quiz->'c') = 'array' and jsonb_array_length(v_quiz->'c') > 0 then
    select count(*) into v_score from jsonb_array_elements(v_quiz->'c') with ordinality as t(elem, idx)
      where (elem->>2)::int = (p_answers->>((idx - 1)::int))::int;
    v_total := jsonb_array_length(v_quiz->'c');
  elsif jsonb_typeof(v_quiz->'q') = 'array' and jsonb_array_length(v_quiz->'q') > 0 then
    select count(*) into v_score from jsonb_array_elements(v_quiz->'q') with ordinality as t(elem, idx)
      where (elem->>1)::int = (p_answers->>((idx - 1)::int))::int;
    v_total := jsonb_array_length(v_quiz->'q');
  else
    raise exception 'bad quiz';
  end if;

  v_at := coalesce(p_at, (extract(epoch from now()) * 1000)::bigint);

  update public.scores set score = v_score, answers = p_answers, at = v_at, revenge_used = true
    where tree_code = p_tree_code and name = v_name;

  v_changes := public.re_rank(p_tree_code);
  for v_change in select * from jsonb_array_elements(v_changes) loop
    if (v_change->>'name') <> v_name then
      insert into public.battles(tree_code, name, from_zone, to_zone, by_name, at)
      values (p_tree_code, v_change->>'name', v_change->>'from', v_change->>'to', v_name, v_at);
    end if;
  end loop;

  select zone into v_zone from public.scores where tree_code = p_tree_code and name = v_name;
  return json_build_object('score', v_score, 'zone', v_zone, 'total', v_total);
end;
$$;

-- ============ 7) board: ranked list, anon-safe ============
create or replace view public.score_board as
select tree_code,
  case when is_anon and not revealed and now() < public.reveal_time() then '神秘人' else name end as name,
  score, zone, at
from public.scores;

create or replace function public.get_board(p_code text)
returns json language sql security definer set search_path = public as $$
  select coalesce(json_agg(t), '[]'::json) from (
    select
      s.id,
      case when s.is_anon and not s.revealed and now() < public.reveal_time() then '神秘人' else s.name end as name,
      s.score,
      s.zone,
      s.at,
      (s.is_anon and not s.revealed and now() < public.reveal_time()) as is_anon,
      s.revealed
    from public.scores s
    where s.tree_code = p_code
    order by s.score desc, s.at asc
  ) t;
$$;

-- ============ 8) guess an anonymous ball ============
create or replace function public.guess_ball(p_tree_code text, p_score_id bigint, p_guess text)
returns json language plpgsql security definer set search_path = public as $$
declare
  v_real text;
  v_used int;
  v_at bigint;
begin
  select name into v_real from public.scores
    where id = p_score_id and tree_code = p_tree_code and is_anon and not revealed;
  if not found then
    return json_build_object('ok', false, 'reason', 'not_anon');
  end if;
  if now() >= public.reveal_time() then
    return json_build_object('ok', false, 'reason', 'revealed');
  end if;
  select count(*) into v_used from public.guesses where score_id = p_score_id and ok = false;
  if v_used >= 3 then
    return json_build_object('ok', false, 'reason', 'no_more', 'left', 0);
  end if;
  v_at := (extract(epoch from now()) * 1000)::bigint;
  if lower(btrim(coalesce(p_guess, ''))) = lower(v_real) then
    update public.scores set revealed = true where id = p_score_id;
    insert into public.guesses(tree_code, score_id, guess, ok, at)
      values (p_tree_code, p_score_id, left(btrim(coalesce(p_guess, '')), 12), true, v_at);
    return json_build_object('ok', true, 'name', v_real);
  else
    insert into public.guesses(tree_code, score_id, guess, ok, at)
      values (p_tree_code, p_score_id, left(btrim(coalesce(p_guess, '')), 12), false, v_at);
    return json_build_object('ok', false, 'reason', 'wrong', 'left', 3 - v_used - 1);
  end if;
end;
$$;

-- ============ 9) wishes ============
create or replace function public.submit_wish(p_tree_code text, p_name text, p_wish text)
returns json language plpgsql security definer set search_path = public as $$
declare
  v_name text;
  v_wish text;
begin
  if not exists (select 1 from public.trees where code = p_tree_code) then
    raise exception 'tree not found';
  end if;
  v_name := left(btrim(regexp_replace(coalesce(p_name, ''), '[\r\n\t]', ' ', 'g')), 12);
  v_wish := left(btrim(coalesce(p_wish, '')), 140);
  if v_name = '' or v_wish = '' then raise exception 'invalid wish'; end if;
  insert into public.wishes(tree_code, name, wish, at)
  values (p_tree_code, v_name, v_wish, (extract(epoch from now()) * 1000)::bigint)
  on conflict (tree_code, name) do update set wish = excluded.wish, at = excluded.at;
  return json_build_object('ok', true);
end;
$$;

-- locked before reveal: only who wished (names), no content; after reveal: full list
create or replace function public.get_wishes(p_code text)
returns json language plpgsql security definer set search_path = public as $$
begin
  if now() >= public.reveal_time() then
    return (
      select coalesce(json_agg(t), '[]'::json) from (
        select id, name, wish, response, at from public.wishes
        where tree_code = p_code order by at asc
      ) t
    );
  else
    return (
      select coalesce(json_agg(t), '[]'::json) from (
        select name, at from public.wishes
        where tree_code = p_code order by at asc
      ) t
    );
  end if;
end;
$$;

create or replace function public.respond_wish(p_admin_key text, p_wish_id bigint, p_response text)
returns json language plpgsql security definer set search_path = public as $$
declare
  v_tree text;
begin
  if now() < public.reveal_time() then raise exception 'still locked'; end if;
  select tree_code into v_tree from public.wishes where id = p_wish_id;
  if not found then raise exception 'wish not found'; end if;
  if not exists (select 1 from public.trees where code = v_tree and admin_key = p_admin_key) then
    raise exception 'bad admin key';
  end if;
  update public.wishes set response = left(btrim(coalesce(p_response, '')), 140) where id = p_wish_id;
  return json_build_object('ok', true);
end;
$$;

-- ============ 10) advent calendar ============
create or replace function public.set_advent(
  p_admin_key text, p_tree_code text, p_day integer, p_title text, p_body text, p_img text default null
) returns json language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.trees where code = p_tree_code and admin_key = p_admin_key) then
    raise exception 'bad admin key';
  end if;
  if p_day is null or p_day < 13 or p_day > 24 then raise exception 'bad day'; end if;
  insert into public.advent(tree_code, day, title, body, img)
  values (p_tree_code, p_day, left(btrim(coalesce(p_title, '')), 30), left(btrim(coalesce(p_body, '')), 500), nullif(left(coalesce(p_img, ''), 300), ''))
  on conflict (tree_code, day) do update set title = excluded.title, body = excluded.body, img = excluded.img;
  return json_build_object('ok', true);
end;
$$;

-- a box opens on its Dec day (Asia/Shanghai); everything opens after reveal time
create or replace function public.get_advent(p_code text)
returns json language plpgsql security definer set search_path = public as $$
declare
  v_today int;
  v_open_all boolean;
begin
  v_today := extract(day from (now() at time zone 'Asia/Shanghai'))::int;
  v_open_all := now() >= public.reveal_time()
    or (extract(month from (now() at time zone 'Asia/Shanghai'))::int <> 12);
  return (
    select coalesce(json_agg(t), '[]'::json) from (
      select
        d.day,
        case when v_open_all or d.day <= v_today then a.title end as title,
        case when v_open_all or d.day <= v_today then a.body end as body,
        case when v_open_all or d.day <= v_today then a.img end as img,
        (v_open_all or d.day <= v_today) as open,
        (a.id is not null) as has_content
      from generate_series(13, 24) as d(day)
      left join public.advent a on a.tree_code = p_code and a.day = d.day
      order by d.day asc
    ) t
  );
end;
$$;

-- ============ 11) battle reports ============
create or replace function public.get_notifications(p_tree_code text, p_name text)
returns json language sql security definer set search_path = public as $$
  select coalesce(json_agg(t), '[]'::json) from (
    select from_zone, to_zone, by_name, at
    from public.battles
    where tree_code = p_tree_code and name = left(btrim(coalesce(p_name, '')), 12)
    order by at desc limit 20
  ) t;
$$;

-- ============ 12) forest ============
create or replace function public.get_forest(p_code text)
returns json language plpgsql security definer set search_path = public as $$
declare
  v_nodes json;
  v_edges json;
begin
  with direct as (
    select to_code as code from public.links where from_code = p_code
    union
    select from_code as code from public.links where to_code = p_code
  ),
  one_hop as (select distinct code from direct limit 20),
  two_hop as (
    select distinct l2.code from (
      select to_code as code from public.links where from_code in (select code from one_hop)
      union
      select from_code as code from public.links where to_code in (select code from one_hop)
    ) l2
    where l2.code <> p_code and l2.code not in (select code from one_hop)
    limit 20
  ),
  all_codes as (
    select p_code as code union select code from one_hop union select code from two_hop
  )
  select json_agg(json_build_object(
    'code', c.code,
    'owner', (select coalesce(t.quiz->>'owner', t.quiz->>'n') from public.trees t where t.code = c.code),
    'balls', (select count(*) from public.scores s where s.tree_code = c.code),
    'center', c.code = p_code
  )) into v_nodes
  from all_codes c
  where exists (select 1 from public.trees t where t.code = c.code);

  with all_codes as (
    select p_code as code
    union
    select to_code from public.links where from_code = p_code
    union
    select from_code from public.links where to_code = p_code
  ),
  expanded as (
    select code from all_codes
    union
    select to_code as code from public.links where from_code in (select code from all_codes)
    union
    select from_code as code from public.links where to_code in (select code from all_codes)
  )
  select json_agg(json_build_object('from', l.from_code, 'to', l.to_code)) into v_edges
  from public.links l
  where l.from_code in (select code from expanded) and l.to_code in (select code from expanded);

  return json_build_object('nodes', coalesce(v_nodes, '[]'::json), 'edges', coalesce(v_edges, '[]'::json));
end;
$$;

-- ============ 13) tree meta ============
create or replace function public.get_meta(p_code text)
returns json language sql security definer set search_path = public as $$
  select json_build_object(
    'balls', (select count(*) from public.scores where tree_code = p_code),
    'wishes', (select count(*) from public.wishes where tree_code = p_code),
    'links', (select count(*) from public.links where from_code = p_code or to_code = p_code),
    'advent_filled', (select count(*) from public.advent where tree_code = p_code),
    'revealed', now() >= public.reveal_time(),
    'settled', now() >= public.settle_time(),
    'reveal_at', public.reveal_time(),
    'has_admin', exists (select 1 from public.trees where code = p_code and admin_key is not null)
  );
$$;

-- ============ 14) one-time re-rank for existing trees (no battle reports) ============
do $$
declare
  c text;
begin
  for c in select code from public.trees loop
    perform public.re_rank(c);
  end loop;
end;
$$;

-- ============ 15) grants ============
grant usage on schema public to anon, authenticated;

revoke all on public.trees from anon, authenticated;
grant insert on public.trees to anon, authenticated;

revoke all on public.scores from anon, authenticated;
revoke all on public.wishes from anon, authenticated;
revoke all on public.battles from anon, authenticated;
revoke all on public.advent from anon, authenticated;
revoke all on public.links from anon, authenticated;
revoke all on public.guesses from anon, authenticated;

grant select on public.score_board to anon, authenticated;

grant execute on function public.get_tree(text) to anon, authenticated;
grant execute on function public.reveal_time() to anon, authenticated;
grant execute on function public.settle_time() to anon, authenticated;
grant execute on function public.submit_score(text, text, jsonb, boolean, bigint, text) to anon, authenticated;
grant execute on function public.submit_revenge(text, text, jsonb, bigint) to anon, authenticated;
grant execute on function public.get_board(text) to anon, authenticated;
grant execute on function public.guess_ball(text, bigint, text) to anon, authenticated;
grant execute on function public.submit_wish(text, text, text) to anon, authenticated;
grant execute on function public.get_wishes(text) to anon, authenticated;
grant execute on function public.respond_wish(text, bigint, text) to anon, authenticated;
grant execute on function public.set_advent(text, text, integer, text, text, text) to anon, authenticated;
grant execute on function public.get_advent(text) to anon, authenticated;
grant execute on function public.get_notifications(text, text) to anon, authenticated;
grant execute on function public.get_forest(text) to anon, authenticated;
grant execute on function public.get_meta(text) to anon, authenticated;

-- drop the old v2 submit_score signature so old clients fail loudly instead of half-working
drop function if exists public.submit_score(text, text, jsonb, bigint);

-- ============ 16) verify: expect 15 functions + 1 view ============
select proname as function_ready from pg_proc
where proname in ('get_tree','submit_score','submit_revenge','get_board','guess_ball','submit_wish','get_wishes','respond_wish','set_advent','get_advent','get_notifications','get_forest','get_meta','re_rank','reveal_time','settle_time')
order by proname;
select table_name as view_ready from information_schema.views
where table_schema = 'public' and table_name = 'score_board';
