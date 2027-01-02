create schema if not exists club;
revoke all on schema club from public, anon, authenticated;

create table club.settings(id int primary key default 1 check(id=1), code text not null default substr(replace(gen_random_uuid()::text,'-',''),1,12));
insert into club.settings default values;

create table club.members(
  id uuid primary key default gen_random_uuid(),
  token uuid not null unique default gen_random_uuid(),
  email text not null unique check(email = lower(email)),
  name text not null, place text not null, tz text not null,
  created_at timestamptz not null default now());

create table club.books(
  id uuid primary key default gen_random_uuid(),
  member_id uuid references club.members on delete set null,
  title text not null, author text not null default '', cover text not null default '',
  created_at timestamptz not null default now());

create table club.votes(
  member_id uuid references club.members on delete cascade,
  book_id uuid references club.books on delete cascade,
  primary key(member_id, book_id));

create table club.months(
  month date primary key check(extract(day from month)=1),
  book_id uuid references club.books,
  slot timestamptz, confirmed_by uuid references club.members on delete set null, confirmed_at timestamptz,
  event_id text, meet_url text, invited text[] not null default '{}');

create table club.answers(
  member_id uuid references club.members on delete cascade,
  month date, slots timestamptz[] not null,
  primary key(member_id, month));

alter table club.settings enable row level security;
alter table club.members enable row level security;
alter table club.books enable row level security;
alter table club.votes enable row level security;
alter table club.months enable row level security;
alter table club.answers enable row level security;

-- Last four weekend days of the month at 10, 11 and 12 in Korea.
create function club.options(p_month date) returns setof timestamptz language sql stable set search_path='' as $$
  select (d + make_interval(hours => h)) at time zone 'Asia/Seoul'
  from (select d from generate_series(p_month::timestamp, p_month + interval '1 month' - interval '1 day', interval '1 day') d
        where extract(isodow from d) >= 6 order by d desc limit 4) x cross join unnest(array[10,11,12]) h order by 1 $$;

-- The month being planned: the first one that still has a time ahead and whose meeting is not over.
create function club.current_month() returns date language sql stable set search_path='' as $$
  select g::date from generate_series(greatest('2027-01-01'::timestamp, date_trunc('month', now() at time zone 'Asia/Seoul')),
                                      now() at time zone 'Asia/Seoul' + interval '6 months', interval '1 month') g
  left join club.months m on m.month = g::date
  where case when m.slot is not null then m.slot > now() - interval '3 hours'
             else (select max(o) from club.options(g::date) o) > now() end
  order by g limit 1 $$;

create function club.me(p_token uuid) returns club.members language plpgsql stable set search_path='' as $$
declare r club.members; begin
  select * into r from club.members where token = p_token;
  if r.id is null then raise exception 'signed_out'; end if;
  return r; end $$;

create function public.club_join(p_code text, p_email text, p_name text, p_place text, p_tz text) returns uuid
language plpgsql security definer set search_path='' as $$
declare e text := lower(trim(p_email)); n text := trim(p_name); t uuid; begin
  if not exists(select 1 from club.settings where code = p_code) then raise exception 'bad_link'; end if;
  if e !~ '^[^@\s,;<>"]+@[^@\s,;<>"]+\.[a-z]{2,}$' or length(e) > 120 then raise exception 'bad_email'; end if;
  if length(n) not between 1 and 20 or n ~ '[<>\n]' then raise exception 'bad_name'; end if;
  if length(p_place) not between 1 and 40 or p_tz not in ('Asia/Seoul','America/New_York','America/Chicago','America/Denver','America/Los_Angeles','America/Phoenix','America/Anchorage','Pacific/Honolulu')
    then raise exception 'bad_place'; end if;
  lock table club.members in share row exclusive mode;
  if not exists(select 1 from club.members where email = e) and (select count(*) from club.members) >= 15 then raise exception 'full'; end if;
  insert into club.members(email,name,place,tz) values(e,n,p_place,p_tz)
    on conflict(email) do update set name=excluded.name, place=excluded.place, tz=excluded.tz returning token into t;
  return t; end $$;

-- Everything the page shows. Never includes an email address.
create function public.club_state(p_token uuid) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare u club.members := club.me(p_token); m date := club.current_month(); r club.months; begin
  select * into r from club.months where month = m;
  return jsonb_build_object(
    'me', jsonb_build_object('id',u.id,'name',u.name,'place',u.place,'tz',u.tz),
    'month', m, 'now', now(), 'book_id', r.book_id, 'slot', r.slot,
    'confirmed_by', (select name from club.members where id = r.confirmed_by),
    'sent', r.event_id is not null, 'meet_url', r.meet_url,
    'options', (select jsonb_agg(o order by o) from club.options(m) o where o > now()),
    'members', (select jsonb_agg(jsonb_build_object('id',x.id,'name',x.name,'place',x.place,'tz',x.tz,'slots',a.slots) order by x.created_at)
                from club.members x left join club.answers a on a.member_id = x.id and a.month = m),
    'books', coalesce((select jsonb_agg(jsonb_build_object('id',b.id,'title',b.title,'author',b.author,'cover',b.cover,'by',b.member_id,
                'votes', coalesce((select jsonb_agg(v.member_id) from club.votes v where v.book_id=b.id),'[]')) order by b.created_at)
                from club.books b where b.id is not distinct from r.book_id or not exists(select 1 from club.months q where q.book_id=b.id)),'[]'),
    'past', coalesce((select jsonb_agg(jsonb_build_object('month',q.month,'title',b.title,'cover',b.cover) order by q.month)
                from club.months q join club.books b on b.id=q.book_id where q.month < m),'[]'));
end $$;

create function public.club_add_book(p_token uuid, p_title text, p_author text, p_cover text) returns uuid
language plpgsql security definer set search_path='' as $$
declare u club.members := club.me(p_token); i uuid; begin
  if length(trim(p_title)) not between 1 and 150 or length(p_author) > 100 then raise exception 'bad_book'; end if;
  if p_cover <> '' and (length(p_cover) > 150000 or p_cover !~ '^(https://covers\.openlibrary\.org/b/id/[0-9]+-M\.jpg|data:image/jpeg;base64,[A-Za-z0-9+/=]+)$') then raise exception 'bad_cover'; end if;
  perform 1 from club.members where id = u.id for update;
  if (select count(*) from club.books b where b.member_id = u.id and not exists(select 1 from club.months q where q.book_id=b.id)) >= 3 then raise exception 'three_books'; end if;
  insert into club.books(member_id,title,author,cover) values(u.id,trim(p_title),trim(p_author),p_cover) returning id into i;
  insert into club.votes values(u.id,i);
  return i; end $$;

create function public.club_remove_book(p_token uuid, p_book uuid) returns void language plpgsql security definer set search_path='' as $$
declare u club.members := club.me(p_token); begin
  if exists(select 1 from club.months where book_id = p_book) then raise exception 'book_chosen'; end if;
  delete from club.books where id = p_book and member_id = u.id; end $$;

create function public.club_vote(p_token uuid, p_book uuid, p_on boolean) returns void language plpgsql security definer set search_path='' as $$
declare u club.members := club.me(p_token); begin
  if p_on then insert into club.votes values(u.id,p_book) on conflict do nothing;
  else delete from club.votes where member_id=u.id and book_id=p_book; end if; end $$;

create function public.club_choose_book(p_token uuid, p_month date, p_book uuid) returns void language plpgsql security definer set search_path='' as $$
begin
  perform club.me(p_token);
  if p_month is distinct from club.current_month() then raise exception 'old_month'; end if;
  if exists(select 1 from club.months where book_id = p_book and month <> p_month) then raise exception 'book_chosen'; end if;
  insert into club.months(month,book_id) values(p_month,p_book)
    on conflict(month) do update set book_id = excluded.book_id where club.months.event_id is null;
  if not found then raise exception 'already_sent'; end if; end $$;

create function public.club_set_times(p_token uuid, p_month date, p_slots timestamptz[]) returns void language plpgsql security definer set search_path='' as $$
declare u club.members := club.me(p_token); begin
  if p_month is distinct from club.current_month() then raise exception 'old_month'; end if;
  if p_slots is null or exists(select 1 from unnest(p_slots) s where s is null or s not in (select club.options(p_month))) then raise exception 'bad_time'; end if;
  insert into club.answers values(u.id,p_month,p_slots) on conflict(member_id,month) do update set slots=excluded.slots; end $$;

create function public.club_confirm(p_token uuid, p_month date, p_slot timestamptz) returns void language plpgsql security definer set search_path='' as $$
declare u club.members := club.me(p_token); begin
  if p_month is distinct from club.current_month() then raise exception 'old_month'; end if;
  if p_slot is not null and (p_slot <= now() or p_slot not in (select club.options(p_month))) then raise exception 'bad_time'; end if;
  insert into club.months(month,slot,confirmed_by,confirmed_at) values(p_month,p_slot,u.id,case when p_slot is not null then now() end)
    on conflict(month) do update set slot=excluded.slot, confirmed_by=excluded.confirmed_by, confirmed_at=excluded.confirmed_at
    where club.months.event_id is null and (club.months.slot is null or excluded.slot is null);
  if not found then raise exception 'already_confirmed'; end if; end $$;

-- For the invitation job only (not reachable from the site).
-- Waits 10 minutes after confirming, so a mistake can be undone first.
create view club.invites_due as
select m.month, m.event_id, m.slot as start_at, m.slot + interval '1 hour' as end_at,
  'Girls Book Club' || coalesce(': ' || b.title, '') as summary,
  concat_ws(E'\n', 'Book of the month: ' || b.title || case when b.author<>'' then ' by '||b.author else '' end,
    (select string_agg(x.name||' ('||x.place||'): '||to_char(m.slot at time zone x.tz,'Dy Mon FMDD, FMHH12 AM'), E'\n' order by x.created_at) from club.members x)) as description,
  (select array_agg(x.email order by x.created_at) from club.members x) as all_emails,
  (select array_agg(x.email order by x.created_at) from club.members x where x.email <> all(m.invited)) as new_emails
from club.months m left join club.books b on b.id = m.book_id
where m.slot > now() and m.confirmed_at < now() - interval '10 minutes'
  and exists(select 1 from club.members x where x.email <> all(m.invited));

revoke all on all functions in schema club from public;
revoke all on function public.club_join, public.club_state, public.club_add_book, public.club_remove_book, public.club_vote, public.club_choose_book, public.club_set_times, public.club_confirm from public;
grant execute on function public.club_join, public.club_state, public.club_add_book, public.club_remove_book, public.club_vote, public.club_choose_book, public.club_set_times, public.club_confirm to anon;

with b as (insert into club.books(title,author,cover) values('Amusing Ourselves to Death','Neil Postman','cover-2027-01.png') returning id)
insert into club.months(month,book_id) select '2027-01-01', id from b;

create function public.club_update_me(p_token uuid, p_name text, p_place text, p_tz text) returns void
language plpgsql security definer set search_path='' as $$
declare u club.members := club.me(p_token); n text := trim(p_name); begin
  if length(n) not between 1 and 20 or n ~ '[<>\n]' then raise exception 'bad_name'; end if;
  if length(p_place) not between 1 and 40 or p_tz not in ('Asia/Seoul','America/New_York','America/Chicago','America/Denver','America/Los_Angeles','America/Phoenix','America/Anchorage','Pacific/Honolulu')
    then raise exception 'bad_place'; end if;
  update club.members set name = n, place = p_place, tz = p_tz where id = u.id; end $$;
revoke all on function public.club_update_me from public;
grant execute on function public.club_update_me to anon;

-- Next month's book, moving a sent meeting, notes, reviews and the shelf.
alter table club.months add column sent_slot timestamptz;
update club.months set sent_slot = slot where event_id is not null;

create table club.notes(
  id uuid primary key default gen_random_uuid(),
  member_id uuid not null references club.members on delete cascade,
  book_id uuid not null references club.books on delete cascade,
  text text not null check(length(text) between 1 and 300),
  created_at timestamptz not null default now());
create table club.reviews(
  member_id uuid references club.members on delete cascade,
  book_id uuid references club.books on delete cascade,
  stars int not null check(stars between 1 and 5),
  text text not null default '' check(length(text) <= 140),
  primary key(member_id, book_id));
alter table club.notes enable row level security;
alter table club.reviews enable row level security;

-- Replaces club_state. Covers the page already has (p_known) come back as null, to save data.
create function public.club_home(p_token uuid, p_known uuid[]) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare u club.members := club.me(p_token); m date := club.current_month(); n date := (m + interval '1 month')::date; r club.months; nb uuid; begin
  select * into r from club.months where month = m;
  select book_id into nb from club.months where month = n;
  return jsonb_build_object(
    'me', jsonb_build_object('id',u.id,'name',u.name,'place',u.place,'tz',u.tz),
    'month', m, 'book_id', r.book_id, 'slot', r.slot, 'next_month', n, 'next_book_id', nb,
    'confirmed_by', (select name from club.members where id = r.confirmed_by),
    'sent', r.event_id is not null and r.sent_slot is not distinct from r.slot,
    'updating', r.event_id is not null and r.sent_slot is distinct from r.slot, 'meet_url', r.meet_url,
    'options', (select jsonb_agg(o order by o) from club.options(m) o where o > now()),
    'members', (select jsonb_agg(jsonb_build_object('id',x.id,'name',x.name,'place',x.place,'tz',x.tz,'slots',a.slots) order by x.created_at)
                from club.members x left join club.answers a on a.member_id = x.id and a.month = m),
    'books', coalesce((select jsonb_agg(jsonb_build_object('id',b.id,'title',b.title,'author',b.author,
                'cover',case when b.id = any(p_known) then null else b.cover end,'by',b.member_id,
                'votes', coalesce((select jsonb_agg(v.member_id) from club.votes v where v.book_id=b.id),'[]')) order by b.created_at)
                from club.books b where b.id is not distinct from r.book_id or b.id is not distinct from nb
                  or not exists(select 1 from club.months q where q.book_id=b.id)),'[]'),
    'shelf', coalesce((select jsonb_agg(jsonb_build_object('month',q.month,'id',b.id,'title',b.title,'author',b.author,
                'cover',case when b.id = any(p_known) then null else b.cover end,
                'done', q.month < m or coalesce(q.slot <= now(), false),
                'reviews', coalesce((select jsonb_agg(jsonb_build_object('by',v.member_id,'stars',v.stars,'text',v.text)) from club.reviews v where v.book_id=b.id),'[]'),
                'notes', coalesce((select jsonb_agg(jsonb_build_object('id',t.id,'by',t.member_id,'text',t.text) order by t.created_at) from club.notes t where t.book_id=b.id),'[]')) order by q.month)
                from club.months q join club.books b on b.id=q.book_id),'[]'));
end $$;

create or replace function public.club_choose_book(p_token uuid, p_month date, p_book uuid) returns void language plpgsql security definer set search_path='' as $$
declare m date := club.current_month(); begin
  perform club.me(p_token);
  if p_month is null or p_month not in (m, (m + interval '1 month')::date) then raise exception 'old_month'; end if;
  lock table club.months in share row exclusive mode;
  if exists(select 1 from club.months where book_id = p_book and month <> p_month) then raise exception 'book_chosen'; end if;
  insert into club.months(month,book_id) values(p_month,p_book)
    on conflict(month) do update set book_id = excluded.book_id where club.months.event_id is null;
  if not found then raise exception 'already_sent'; end if; end $$;

-- Moves a meeting whose invitation went out. p_from is the time the person saw, so two people cannot undo each other.
create function public.club_move_time(p_token uuid, p_month date, p_from timestamptz, p_slot timestamptz) returns void language plpgsql security definer set search_path='' as $$
declare u club.members := club.me(p_token); begin
  if p_month is distinct from club.current_month() then raise exception 'old_month'; end if;
  if p_slot is null or p_slot <= now() or p_slot not in (select club.options(p_month)) then raise exception 'bad_time'; end if;
  update club.months set slot = p_slot, confirmed_by = u.id, confirmed_at = now()
    where month = p_month and slot = p_from and slot > now();
  if not found then raise exception 'already_confirmed'; end if; end $$;

create function public.club_add_note(p_token uuid, p_book uuid, p_text text) returns void language plpgsql security definer set search_path='' as $$
declare u club.members := club.me(p_token); begin
  if length(trim(p_text)) not between 1 and 300 then raise exception 'bad_note'; end if;
  if not exists(select 1 from club.months where book_id = p_book) then raise exception 'bad_book'; end if;
  if (select count(*) from club.notes where member_id = u.id and book_id = p_book) >= 20 then raise exception 'many_notes'; end if;
  insert into club.notes(member_id,book_id,text) values(u.id,p_book,trim(p_text)); end $$;

create function public.club_remove_note(p_token uuid, p_note uuid) returns void language plpgsql security definer set search_path='' as $$
declare u club.members := club.me(p_token); begin delete from club.notes where id = p_note and member_id = u.id; end $$;

create function public.club_review(p_token uuid, p_book uuid, p_stars int, p_text text) returns void language plpgsql security definer set search_path='' as $$
declare u club.members := club.me(p_token); begin
  if p_stars is null or p_stars not between 1 and 5 or length(trim(p_text)) > 140 then raise exception 'bad_review'; end if;
  if not exists(select 1 from club.months where book_id = p_book and (month < club.current_month() or slot <= now())) then raise exception 'not_met'; end if;
  insert into club.reviews values(u.id,p_book,p_stars,trim(p_text)) on conflict(member_id,book_id) do update set stars=excluded.stars, text=excluded.text; end $$;

create or replace view club.invites_due as
select m.month, m.event_id, m.slot as start_at, m.slot + interval '1 hour' as end_at,
  'Girls Book Club' || coalesce(': ' || b.title, '') as summary,
  concat_ws(E'\n', 'Book of the month: ' || b.title || case when b.author<>'' then ' by '||b.author else '' end,
    (select string_agg(x.name||' ('||x.place||'): '||to_char(m.slot at time zone x.tz,'Dy Mon FMDD, FMHH12 AM'), E'\n' order by x.created_at) from club.members x)) as description,
  (select array_agg(x.email order by x.created_at) from club.members x) as all_emails,
  (select array_agg(x.email order by x.created_at) from club.members x where x.email <> all(m.invited)) as new_emails,
  m.event_id is not null and m.sent_slot is distinct from m.slot as moved
from club.months m left join club.books b on b.id = m.book_id
where m.slot > now() and m.confirmed_at < now() - interval '10 minutes'
  and (exists(select 1 from club.members x where x.email <> all(m.invited)) or (m.event_id is not null and m.sent_slot is distinct from m.slot));

revoke all on function public.club_home, public.club_move_time, public.club_add_note, public.club_remove_note, public.club_review from public;
grant execute on function public.club_home, public.club_move_time, public.club_add_note, public.club_remove_note, public.club_review to anon;

-- Genre and a short summary for each book.
alter table club.books add column genre text not null default '' check(length(genre) <= 60), add column about text not null default '' check(length(about) <= 700);

create or replace function public.club_home(p_token uuid, p_known uuid[]) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare u club.members := club.me(p_token); m date := club.current_month(); n date := (m + interval '1 month')::date; r club.months; nb uuid; begin
  select * into r from club.months where month = m;
  select book_id into nb from club.months where month = n;
  return jsonb_build_object(
    'me', jsonb_build_object('id',u.id,'name',u.name,'place',u.place,'tz',u.tz),
    'month', m, 'book_id', r.book_id, 'slot', r.slot, 'next_month', n, 'next_book_id', nb,
    'confirmed_by', (select name from club.members where id = r.confirmed_by),
    'sent', r.event_id is not null and r.sent_slot is not distinct from r.slot,
    'updating', r.event_id is not null and r.sent_slot is distinct from r.slot, 'meet_url', r.meet_url,
    'options', (select jsonb_agg(o order by o) from club.options(m) o where o > now()),
    'members', (select jsonb_agg(jsonb_build_object('id',x.id,'name',x.name,'place',x.place,'tz',x.tz,'slots',a.slots) order by x.created_at)
                from club.members x left join club.answers a on a.member_id = x.id and a.month = m),
    'books', coalesce((select jsonb_agg(jsonb_build_object('id',b.id,'title',b.title,'author',b.author,'genre',b.genre,'about',b.about,
                'cover',case when b.id = any(p_known) then null else b.cover end,'by',b.member_id,
                'votes', coalesce((select jsonb_agg(v.member_id) from club.votes v where v.book_id=b.id),'[]')) order by b.created_at)
                from club.books b where b.id is not distinct from r.book_id or b.id is not distinct from nb
                  or not exists(select 1 from club.months q where q.book_id=b.id)),'[]'),
    'shelf', coalesce((select jsonb_agg(jsonb_build_object('month',q.month,'id',b.id,'title',b.title,'author',b.author,'genre',b.genre,'about',b.about,
                'cover',case when b.id = any(p_known) then null else b.cover end,
                'done', q.month < m or coalesce(q.slot <= now(), false),
                'reviews', coalesce((select jsonb_agg(jsonb_build_object('by',v.member_id,'stars',v.stars,'text',v.text)) from club.reviews v where v.book_id=b.id),'[]'),
                'notes', coalesce((select jsonb_agg(jsonb_build_object('id',t.id,'by',t.member_id,'text',t.text) order by t.created_at) from club.notes t where t.book_id=b.id),'[]')) order by q.month)
                from club.months q join club.books b on b.id=q.book_id),'[]'));
end $$;

drop function public.club_add_book(uuid, text, text, text);
create function public.club_add_book(p_token uuid, p_title text, p_author text, p_cover text, p_genre text default '', p_about text default '') returns uuid
language plpgsql security definer set search_path='' as $$
declare u club.members := club.me(p_token); i uuid; begin
  if length(trim(p_title)) not between 1 and 150 or length(p_author) > 100 or length(p_genre) > 60 or length(p_about) > 700 then raise exception 'bad_book'; end if;
  if p_cover <> '' and (length(p_cover) > 150000 or p_cover !~ '^(https://covers\.openlibrary\.org/b/id/[0-9]+-M\.jpg|data:image/jpeg;base64,[A-Za-z0-9+/=]+)$') then raise exception 'bad_cover'; end if;
  perform 1 from club.members where id = u.id for update;
  if (select count(*) from club.books b where b.member_id = u.id and not exists(select 1 from club.months q where q.book_id=b.id)) >= 3 then raise exception 'three_books'; end if;
  insert into club.books(member_id,title,author,cover,genre,about) values(u.id,trim(p_title),trim(p_author),p_cover,trim(p_genre),trim(p_about)) returning id into i;
  insert into club.votes values(u.id,i);
  return i; end $$;

create function public.club_about(p_token uuid, p_book uuid, p_genre text, p_about text) returns void language plpgsql security definer set search_path='' as $$
begin
  perform club.me(p_token);
  if p_genre is null or p_about is null or length(p_genre) > 60 or length(p_about) > 700 then raise exception 'bad_about'; end if;
  update club.books set genre = trim(p_genre), about = trim(p_about) where id = p_book;
  if not found then raise exception 'gone_book'; end if; end $$;

revoke all on function public.club_add_book, public.club_about from public;
grant execute on function public.club_add_book, public.club_about to anon;

-- A pixel character for each member.
alter table club.members add column pet int check(pet between 0 and 7);
update club.members m set pet = x.n from (select id, ((row_number() over(order by created_at) - 1) % 8)::int n from club.members) x where x.id = m.id;
alter table club.members alter column pet set not null;

create function club.give_pet() returns trigger language plpgsql set search_path='' as $$
begin
  if new.pet is null then
    select p into new.pet from generate_series(0,7) p order by (select count(*) from club.members where pet = p), p limit 1;
  end if;
  return new; end $$;
revoke all on function club.give_pet() from public;
create trigger give_pet before insert on club.members for each row execute function club.give_pet();

create function public.club_pet(p_token uuid, p_pet int) returns void language plpgsql security definer set search_path='' as $$
declare u club.members := club.me(p_token); begin
  if p_pet is null or p_pet not between 0 and 7 then raise exception 'bad_pet'; end if;
  update club.members set pet = p_pet where id = u.id; end $$;
revoke all on function public.club_pet from public;
grant execute on function public.club_pet to anon;

create or replace function public.club_home(p_token uuid, p_known uuid[]) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare u club.members := club.me(p_token); m date := club.current_month(); n date := (m + interval '1 month')::date; r club.months; nb uuid; begin
  select * into r from club.months where month = m;
  select book_id into nb from club.months where month = n;
  return jsonb_build_object(
    'me', jsonb_build_object('id',u.id,'name',u.name,'place',u.place,'tz',u.tz),
    'month', m, 'book_id', r.book_id, 'slot', r.slot, 'next_month', n, 'next_book_id', nb,
    'confirmed_by', (select name from club.members where id = r.confirmed_by),
    'sent', r.event_id is not null and r.sent_slot is not distinct from r.slot,
    'updating', r.event_id is not null and r.sent_slot is distinct from r.slot, 'meet_url', r.meet_url,
    'options', (select jsonb_agg(o order by o) from club.options(m) o where o > now()),
    'members', (select jsonb_agg(jsonb_build_object('id',x.id,'name',x.name,'place',x.place,'tz',x.tz,'pet',x.pet,'slots',a.slots) order by x.created_at)
                from club.members x left join club.answers a on a.member_id = x.id and a.month = m),
    'books', coalesce((select jsonb_agg(jsonb_build_object('id',b.id,'title',b.title,'author',b.author,'genre',b.genre,'about',b.about,
                'cover',case when b.id = any(p_known) then null else b.cover end,'by',b.member_id,
                'votes', coalesce((select jsonb_agg(v.member_id) from club.votes v where v.book_id=b.id),'[]')) order by b.created_at)
                from club.books b where b.id is not distinct from r.book_id or b.id is not distinct from nb
                  or not exists(select 1 from club.months q where q.book_id=b.id)),'[]'),
    'shelf', coalesce((select jsonb_agg(jsonb_build_object('month',q.month,'id',b.id,'title',b.title,'author',b.author,'genre',b.genre,'about',b.about,
                'cover',case when b.id = any(p_known) then null else b.cover end,
                'done', q.month < m or coalesce(q.slot <= now(), false),
                'reviews', coalesce((select jsonb_agg(jsonb_build_object('by',v.member_id,'stars',v.stars,'text',v.text)) from club.reviews v where v.book_id=b.id),'[]'),
                'notes', coalesce((select jsonb_agg(jsonb_build_object('id',t.id,'by',t.member_id,'text',t.text) order by t.created_at) from club.notes t where t.book_id=b.id),'[]')) order by q.month)
                from club.months q join club.books b on b.id=q.book_id),'[]'));
end $$;

-- A legal free copy (PDF or web) for old books.
create function club.free_ok(t text) returns boolean language sql immutable set search_path='' as $$
  select t is not null and length(t) <= 400 and (t = '' or t ~ '^https://(www\.gutenberg\.org|archive\.org|openlibrary\.org|standardebooks\.org)/[^\s<>"'']+$') $$;
revoke all on function club.free_ok(text) from public;
create function club.plain(t text) returns text language sql immutable set search_path='' as $$ select lower(regexp_replace(t, '[[:space:][:punct:]]', '', 'g')) $$;
revoke all on function club.plain(text) from public;
alter table club.books add column free text not null default '' check(club.free_ok(free)),
  add column year int check(year between -3000 and 2100), add column checked boolean not null default false;

create or replace function public.club_home(p_token uuid, p_known uuid[]) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare u club.members := club.me(p_token); m date := club.current_month(); n date := (m + interval '1 month')::date; r club.months; nb uuid; begin
  select * into r from club.months where month = m;
  select book_id into nb from club.months where month = n;
  return jsonb_build_object(
    'me', jsonb_build_object('id',u.id,'name',u.name,'place',u.place,'tz',u.tz),
    'month', m, 'book_id', r.book_id, 'slot', r.slot, 'next_month', n, 'next_book_id', nb,
    'confirmed_by', (select name from club.members where id = r.confirmed_by),
    'sent', r.event_id is not null and r.sent_slot is not distinct from r.slot,
    'updating', r.event_id is not null and r.sent_slot is distinct from r.slot, 'meet_url', r.meet_url,
    'options', (select jsonb_agg(o order by o) from club.options(m) o where o > now()),
    'members', (select jsonb_agg(jsonb_build_object('id',x.id,'name',x.name,'place',x.place,'tz',x.tz,'pet',x.pet,'slots',a.slots) order by x.created_at)
                from club.members x left join club.answers a on a.member_id = x.id and a.month = m),
    'books', coalesce((select jsonb_agg(jsonb_build_object('id',b.id,'title',b.title,'author',b.author,'genre',b.genre,'about',b.about,'free',b.free,'year',b.year,
                'cover',case when b.id = any(p_known) then null else b.cover end,'by',b.member_id,
                'votes', coalesce((select jsonb_agg(v.member_id) from club.votes v where v.book_id=b.id),'[]')) order by b.created_at)
                from club.books b where b.id is not distinct from r.book_id or b.id is not distinct from nb
                  or not exists(select 1 from club.months q where q.book_id=b.id)),'[]'),
    'shelf', coalesce((select jsonb_agg(jsonb_build_object('month',q.month,'id',b.id,'title',b.title,'author',b.author,'genre',b.genre,'about',b.about,'free',b.free,'year',b.year,
                'cover',case when b.id = any(p_known) then null else b.cover end,
                'done', q.month < m or coalesce(q.slot <= now(), false),
                'reviews', coalesce((select jsonb_agg(jsonb_build_object('by',v.member_id,'stars',v.stars,'text',v.text)) from club.reviews v where v.book_id=b.id),'[]'),
                'notes', coalesce((select jsonb_agg(jsonb_build_object('id',t.id,'by',t.member_id,'text',t.text) order by t.created_at) from club.notes t where t.book_id=b.id),'[]')) order by q.month)
                from club.months q join club.books b on b.id=q.book_id),'[]'));
end $$;

drop function public.club_add_book(uuid, text, text, text, text, text);
create function public.club_add_book(p_token uuid, p_title text, p_author text, p_cover text, p_genre text default '', p_about text default '', p_free text default '', p_year int default null) returns uuid
language plpgsql security definer set search_path='' as $$
declare u club.members := club.me(p_token); i uuid; begin
  if length(trim(p_title)) not between 1 and 150 or length(p_author) > 100 or length(p_genre) > 60 or length(p_about) > 700 then raise exception 'bad_book'; end if;
  if p_cover <> '' and (length(p_cover) > 150000 or p_cover !~ '^(https://covers\.openlibrary\.org/b/id/[0-9]+-M\.jpg|data:image/jpeg;base64,[A-Za-z0-9+/=]+)$') then raise exception 'bad_cover'; end if;
  if not club.free_ok(p_free) then raise exception 'bad_free'; end if;
  if p_year not between -3000 and 2100 then raise exception 'bad_year'; end if;
  if exists(select 1 from club.books b where club.plain(b.title) = club.plain(p_title) and (club.plain(b.author) = club.plain(p_author) or b.author = '' or trim(p_author) = '')) then raise exception 'same_book'; end if;
  perform 1 from club.members where id = u.id for update;
  if (select count(*) from club.books b where b.member_id = u.id and not exists(select 1 from club.months q where q.book_id=b.id)) >= 3 then raise exception 'three_books'; end if;
  insert into club.books(member_id,title,author,cover,genre,about,free,year) values(u.id,trim(p_title),trim(p_author),p_cover,trim(p_genre),trim(p_about),p_free,p_year) returning id into i;
  insert into club.votes values(u.id,i);
  return i; end $$;

drop function public.club_about(uuid, uuid, text, text);
create function public.club_about(p_token uuid, p_book uuid, p_genre text, p_about text, p_free text default null, p_year int default null) returns void language plpgsql security definer set search_path='' as $$
begin
  perform club.me(p_token);
  if p_genre is null or p_about is null or length(p_genre) > 60 or length(p_about) > 700 then raise exception 'bad_about'; end if;
  if p_free is not null and not club.free_ok(p_free) then raise exception 'bad_free'; end if;
  if p_year not between -3000 and 2100 then raise exception 'bad_year'; end if;
  update club.books set genre = trim(p_genre), about = trim(p_about), free = coalesce(p_free, free),
    year = case when p_free is null then year else p_year end, checked = checked or p_free is not null where id = p_book;
  if not found then raise exception 'gone_book'; end if; end $$;

revoke all on function public.club_add_book, public.club_about from public;
grant execute on function public.club_add_book, public.club_about to anon;

-- Questions to talk about, one per line.
alter table club.books add column questions text not null default '' check(length(questions) <= 2000);
do $$ declare d text := pg_get_functiondef('public.club_home(uuid,uuid[])'::regprocedure); begin
  if position('''done'', q.month < m' in d) = 0 then raise exception 'club_home changed'; end if;
  execute replace(d, '''done'', q.month < m', '''questions'', b.questions, ''done'', q.month < m');
end $$;
