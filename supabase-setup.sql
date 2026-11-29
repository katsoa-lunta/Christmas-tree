-- 我的圣诞树上，你在哪儿？ —— Supabase 建表脚本（RLS 收紧版 v2）
-- 用法：打开 Supabase 项目 → 左侧 SQL Editor → New query → 粘贴全部内容 → 点 Run
-- ══════════════════════════════════════════════════════════════
-- 本版变化（需配合 v2 版 index.html 使用）：
--   1. trees 不再允许匿名直接读表：问卷只能通过 get_tree(短码) 函数单行获取，
--      防止任何人用 anon key 把全库问卷（含答案）一次性拖走；
--   2. scores 不再允许匿名直接读写：
--        · 提交成绩走 submit_score() 函数 —— 分数在服务端按问卷答案计算，前端传不了假分；
--        · 排行榜走 score_board 视图 —— 只含昵称/分数/区域，不暴露每题答题明细 answers；
--   3. 依旧无需登录、无需注册，玩法完全不变。
-- ══════════════════════════════════════════════════════════════

-- ─────────── 1) 建表（已存在则跳过） ───────────
-- 问卷表：一行 = 一棵树。分享码 code 为主键，quiz 存完整题目与答案。
create table if not exists public.trees (
  code text primary key,
  quiz jsonb not null,
  created_at timestamptz not null default now()
);

-- 成绩表：一行 = 一位朋友的一棵树成绩。
create table if not exists public.scores (
  id bigint generated always as identity primary key,
  tree_code text not null references public.trees(code) on delete cascade,
  name text not null,
  score integer not null,
  zone text not null,
  answers jsonb not null,
  at bigint not null,
  created_at timestamptz not null default now(),
  unique (tree_code, name, at)
);

-- ─────────── 2) 行级安全（RLS） ───────────
alter table public.trees enable row level security;
alter table public.scores enable row level security;

-- trees：任何人可"建树"（玩法需要，无需登录）；
--        不再允许匿名直接读表 —— 读问卷走 get_tree() 函数按短码取单行。
drop policy if exists "trees read" on public.trees;
drop policy if exists "trees insert" on public.trees;
create policy "trees insert" on public.trees for insert with check (true);

-- scores：不建任何策略 = 匿名角色完全无法直接读写这张表。
--        提交成绩走 submit_score()（服务端算分后写入），读排行走 score_board 视图。
drop policy if exists "scores read" on public.scores;
drop policy if exists "scores insert" on public.scores;

-- ─────────── 3) 排行榜视图：只暴露昵称/分数/区域/时间，不暴露答题明细 ───────────
create or replace view public.score_board as
  select tree_code, name, score, zone, at from public.scores;

-- ─────────── 4) 函数：按短码取问卷（防全库枚举） ───────────
create or replace function public.get_tree(p_code text)
returns json
language sql
security definer
set search_path = public
as $$
  select quiz::json from public.trees where code = p_code limit 1;
$$;

-- ─────────── 5) 函数：提交成绩（服务端算分，防伪造分数） ───────────
create or replace function public.submit_score(
  p_tree_code text,
  p_name text,
  p_answers jsonb,
  p_at bigint default null
)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  v_quiz  jsonb;
  v_name  text;
  v_score integer := 0;
  v_total integer := 0;
  v_zone  text;
begin
  -- 入参校验
  v_name := left(btrim(regexp_replace(coalesce(p_name, ''), '[\r\n\t]', ' ', 'g')), 12);
  if v_name = '' then
    raise exception 'invalid name';
  end if;
  if p_answers is null or jsonb_typeof(p_answers) <> 'array' then
    raise exception 'invalid answers';
  end if;

  -- 取问卷（security definer 以表属主身份读，绕过 RLS）
  select quiz into v_quiz from public.trees where code = p_tree_code;
  if not found then
    raise exception 'tree not found';
  end if;

  -- 判分：自定义题 c=[[题干,选项,答案],...]；默认题 q=[[题号,答案],...]
  if jsonb_typeof(v_quiz->'c') = 'array' and jsonb_array_length(v_quiz->'c') > 0 then
    select count(*) into v_score
      from jsonb_array_elements(v_quiz->'c') with ordinality as t(elem, idx)
      where (elem->>2)::int = (p_answers->>(idx - 1))::int;
    v_total := jsonb_array_length(v_quiz->'c');
  elsif jsonb_typeof(v_quiz->'q') = 'array' and jsonb_array_length(v_quiz->'q') > 0 then
    select count(*) into v_score
      from jsonb_array_elements(v_quiz->'q') with ordinality as t(elem, idx)
      where (elem->>1)::int = (p_answers->>(idx - 1))::int;
    v_total := jsonb_array_length(v_quiz->'q');
  else
    raise exception 'bad quiz';
  end if;

  -- 区间（与前端 zoneOf 一致：9+ 树顶 / 7-8 C 位 / 5-6 低枝 / 其余礼物盒）
  v_zone := case when v_score >= 9 then 'top'
                 when v_score >= 7 then 'front'
                 when v_score >= 5 then 'bottom'
                 else 'box' end;

  -- 写入（同一 tree+name+at 重复提交自动忽略）
  insert into public.scores(tree_code, name, score, zone, answers, at)
  values (p_tree_code, v_name, v_score, v_zone,
          p_answers,
          coalesce(p_at, (extract(epoch from now()) * 1000)::bigint))
  on conflict (tree_code, name, at) do nothing;

  return json_build_object('score', v_score, 'zone', v_zone, 'total', v_total);
end;
$$;

-- ─────────── 6) 授权：anon 能做什么，一目了然 ───────────
grant usage on schema public to anon, authenticated;

-- trees：只能插入（建树），不能读、改、删
revoke all on public.trees from anon, authenticated;
grant insert on public.trees to anon, authenticated;

-- scores：什么都不给（提交走函数，读取走视图）
revoke all on public.scores from anon, authenticated;

-- 排行榜视图：可读
grant select on public.score_board to anon, authenticated;

-- 两个函数：可执行
grant execute on function public.get_tree(text) to anon, authenticated;
grant execute on function public.submit_score(text, text, jsonb, bigint) to anon, authenticated;

-- ─────────── 7) 验证：应看到 2 个函数 + 1 个视图 ───────────
select proname as function_ready from pg_proc
 where proname in ('get_tree', 'submit_score') order by proname;
select table_name as view_ready from information_schema.views
 where table_schema = 'public' and table_name = 'score_board';
