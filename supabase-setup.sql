-- 我的圣诞树上，你在哪儿？ —— Supabase 建表脚本
-- 用法：打开 Supabase 项目 → 左侧 SQL Editor → New query → 粘贴全部内容 → 点 Run

-- 1) 问卷表：一行 = 一棵树。分享码 code 为主键，quiz 存完整题目与答案。
create table if not exists public.trees (
  code text primary key,
  quiz jsonb not null,
  created_at timestamptz not null default now()
);

-- 2) 成绩表：一行 = 一位朋友的一棵树成绩。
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

-- 3) 开启行级安全（RLS）：这是权限的核心，防止有人篡改他人成绩。
alter table public.trees enable row level security;
alter table public.scores enable row level security;

-- 4) 权限策略：
--    - 任何人都能读（大家看到同一棵树、同一份排行榜）
--    - 任何人都能插入（建树、提交成绩）
--    - 不允许修改 / 删除（分数一旦提交就改不了，防刷分）
drop policy if exists "trees read" on public.trees;
create policy "trees read" on public.trees for select using (true);
drop policy if exists "trees insert" on public.trees;
create policy "trees insert" on public.trees for insert with check (true);

drop policy if exists "scores read" on public.scores;
create policy "scores read" on public.scores for select using (true);
drop policy if exists "scores insert" on public.scores;
create policy "scores insert" on public.scores for insert with check (true);

-- 5) 表级授权：RLS 只管"行"，还必须把"表"的读写权真正发给 anon 角色。
--    网页用 publishable key = anon 身份，没有这几句就会 401 permission denied。
grant usage on schema public to anon, authenticated;
grant select, insert on public.trees to anon, authenticated;
grant select, insert on public.scores to anon, authenticated;

-- 6) 完成。下面这句可验证：应返回 2 行（trees / scores）。
select tablename from pg_tables where schemaname = 'public' order by tablename;
