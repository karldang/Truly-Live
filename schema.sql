-- =====================================================================
-- Thử thách mỗi ngày — cấu trúc database cho Supabase
-- Cách dùng: Supabase Dashboard > SQL Editor > New query > dán toàn bộ > Run
-- Chạy lại nhiều lần vẫn an toàn (không xóa dữ liệu).
-- =====================================================================

-- ---------- 1. BẢNG ----------

create table if not exists public.players (
  id         uuid primary key references auth.users(id) on delete cascade,
  name       text not null default 'Người chơi',
  points     int  not null default 0,
  wpts       int  not null default 0,      -- điểm tuần này
  week       text,                          -- thứ Hai của tuần, dạng YYYY-MM-DD
  streak     int  not null default 0,
  last_day   text,                          -- ngày gần nhất có làm nhiệm vụ
  day        text,                          -- ngày của danh sách "done"
  done       int[] not null default '{}',   -- chỉ số nhiệm vụ đã xong hôm nay
  created_at timestamptz not null default now()
);

create table if not exists public.posts (
  id         bigint generated always as identity primary key,
  user_id    uuid not null references public.players(id) on delete cascade,
  task       int  not null check (task between 0 and 19),
  img        text not null,
  created_at timestamptz not null default now()
);
create index if not exists posts_created_idx on public.posts (created_at desc);

create table if not exists public.likes (
  post_id bigint not null references public.posts(id) on delete cascade,
  user_id uuid   not null default auth.uid() references public.players(id) on delete cascade,
  primary key (post_id, user_id)
);

-- Rút gọn tên hiển thị về tối đa 24 ký tự khi tạo người chơi
create or replace function public.players_clean() returns trigger
language plpgsql as $$
begin
  new.name := left(coalesce(nullif(btrim(new.name), ''), 'Người chơi'), 24);
  return new;
end $$;

drop trigger if exists players_clean_ins on public.players;
create trigger players_clean_ins before insert on public.players
  for each row execute function public.players_clean();

-- ---------- 2. QUYỀN + RLS ----------
-- Người dùng KHÔNG được tự sửa điểm. Điểm chỉ đổi qua hàm complete_task().

alter table public.players enable row level security;
alter table public.posts   enable row level security;
alter table public.likes   enable row level security;

revoke all on public.players, public.posts, public.likes from anon, authenticated;

grant select on public.players to authenticated;
grant insert (id, name) on public.players to authenticated;
grant select on public.posts to authenticated;
grant select, delete on public.likes to authenticated;
grant insert (post_id, user_id) on public.likes to authenticated;

drop policy if exists players_read on public.players;
create policy players_read on public.players for select to authenticated using (true);

drop policy if exists players_insert_self on public.players;
create policy players_insert_self on public.players for insert to authenticated
  with check (id = auth.uid());

drop policy if exists posts_read on public.posts;
create policy posts_read on public.posts for select to authenticated using (true);

drop policy if exists likes_read on public.likes;
create policy likes_read on public.likes for select to authenticated using (true);

drop policy if exists likes_insert_self on public.likes;
create policy likes_insert_self on public.likes for insert to authenticated
  with check (user_id = auth.uid());

drop policy if exists likes_delete_self on public.likes;
create policy likes_delete_self on public.likes for delete to authenticated
  using (user_id = auth.uid());

-- ---------- 3. HÀM TÍNH ĐIỂM ----------
-- Quy tắc lấy đúng từ index.html:
--   nhiệm vụ thường +10, nhiệm vụ khó (chỉ số 0,6,10,17,18,19) +25
--   nhiệm vụ đầu tiên trong ngày: cộng thêm min(chuỗi ngày, 7)
--   đủ 5 nhiệm vụ trong ngày: +20 thưởng

create or replace function public.complete_task(
  p_task int, p_img text, p_day text, p_week text
) returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid    uuid := auth.uid();
  v_p      public.players%rowtype;
  v_date   date;
  v_day    text;
  v_week   text;
  v_done   int[];
  v_add    int;
  v_streak int;
  v_hard   int[] := array[0,6,10,17,18,19];
begin
  if v_uid is null then raise exception 'not authenticated'; end if;
  if p_task is null or p_task < 0 or p_task > 19 then raise exception 'bad task'; end if;

  -- ảnh phải nằm trong thư mục của chính người dùng trong bucket photos
  if p_img is null or length(p_img) > 600
     or p_img !~ '^https://'
     or position('/storage/v1/object/public/photos/' || v_uid::text || '/' in p_img) = 0 then
    raise exception 'bad image';
  end if;

  begin
    v_date := p_day::date;
  exception when others then
    raise exception 'bad day';
  end;
  -- cho phép lệch múi giờ tối đa 1 ngày so với giờ máy chủ (UTC)
  if abs(v_date - (now() at time zone 'utc')::date) > 1 then raise exception 'bad day'; end if;

  v_day  := to_char(v_date, 'YYYY-MM-DD');
  v_week := to_char(v_date - (extract(isodow from v_date)::int - 1), 'YYYY-MM-DD');

  select * into v_p from public.players where id = v_uid for update;
  if not found then raise exception 'no player'; end if;

  if v_p.day is not null and v_p.day > v_day then raise exception 'day went backwards'; end if;

  v_done := case when v_p.day = v_day then v_p.done else '{}'::int[] end;
  if p_task = any(v_done) then raise exception 'already done'; end if;
  if coalesce(array_length(v_done, 1), 0) >= 5 then raise exception 'daily limit'; end if;

  v_add    := case when p_task = any(v_hard) then 25 else 10 end;
  v_streak := v_p.streak;

  if coalesce(array_length(v_done, 1), 0) = 0 then
    if v_p.last_day = to_char(v_date - 1, 'YYYY-MM-DD') then
      v_streak := v_p.streak + 1;
    elsif v_p.last_day = v_day then
      v_streak := greatest(v_p.streak, 1);
    else
      v_streak := 1;
    end if;
    v_add := v_add + least(v_streak, 7);
  end if;

  v_done := v_done || p_task;
  if array_length(v_done, 1) = 5 then v_add := v_add + 20; end if;

  update public.players set
    points   = points + v_add,
    wpts     = (case when week = v_week then wpts else 0 end) + v_add,
    week     = v_week,
    streak   = v_streak,
    last_day = v_day,
    day      = v_day,
    done     = v_done
  where id = v_uid;

  insert into public.posts (user_id, task, img) values (v_uid, p_task, p_img);
end $$;

revoke all on function public.complete_task(int, text, text, text) from public, anon;
grant execute on function public.complete_task(int, text, text, text) to authenticated;

-- ---------- 4. KHO ẢNH (Storage) ----------
-- Bucket công khai (ảnh xem được qua link), chỉ cho tải lên vào thư mục của chính mình,
-- tối đa 5 MB mỗi ảnh.

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('photos', 'photos', true, 5242880, array['image/jpeg','image/png','image/webp'])
on conflict (id) do update
  set public = true,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists photos_upload_own_folder on storage.objects;
create policy photos_upload_own_folder on storage.objects
  for insert to authenticated
  with check (bucket_id = 'photos' and (storage.foldername(name))[1] = auth.uid()::text);
