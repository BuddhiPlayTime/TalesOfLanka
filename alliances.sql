begin;
create table if not exists public.alliances (
 id uuid primary key default gen_random_uuid(),
 name text not null check (char_length(name) between 3 and 32 and name !~ '[[:cntrl:]]'),
 created_at timestamptz not null default now()
);
create unique index if not exists alliance_names on public.alliances(lower(name));
create table if not exists public.alliance_people (
 id uuid primary key default gen_random_uuid(),
 aid uuid not null references public.alliances on delete cascade,
 player uuid not null references auth.users on delete cascade,
 rank text not null check(rank in ('owner','officer','member','pending')),
 since timestamptz not null default now(),
 unique(aid,player)
);
create unique index if not exists one_alliance on public.alliance_people(player) where rank <> 'pending';
create unique index if not exists one_leader on public.alliance_people(aid) where rank='owner';
create index if not exists alliance_by_player on public.alliance_people(player);
alter table public.alliances enable row level security;
alter table public.alliance_people enable row level security;
revoke all on public.alliances,public.alliance_people from public,anon,authenticated;

create or replace function public.alliance_window(action text default 'view', target uuid default null, term text default '', page_no integer default 1)
returns jsonb language plpgsql security definer set search_path='' as $guild$
declare
 me uuid:=auth.uid();
 clan uuid;
 myrank text;
 person uuid;
 label text:=btrim(term);
 directory jsonb;
begin
 if me is null then raise exception 'Sign in first.'; end if;
 if action <> 'view' then
   if action in ('accept','decline','promote','demote') then
     select player into person from public.alliance_people where id=target;
   end if;
   -- Serialize membership changes even when two alliances accept the same applicant.
   perform 1 from public.player_saves where user_id in (me,person) order by user_id for update;
   if not exists(select from public.player_saves where user_id=me) then raise exception 'Save your village first.'; end if;
 end if;
 select aid,rank into clan,myrank from public.alliance_people where player=me and rank<>'pending';
 if action='create' and clan is null then
   if label is null or length(label) not between 3 and 32 or label ~ '[[:cntrl:]]' then raise exception 'Use 3 to 32 characters.'; end if;
   insert into public.alliances(name) values(label) on conflict do nothing returning id into clan;
   if clan is null then raise exception 'That alliance name is taken.'; end if;
   delete from public.alliance_people where player=me;
   insert into public.alliance_people(aid,player,rank) values(clan,me,'owner');
 elsif action='request' and clan is null then
   insert into public.alliance_people(aid,player,rank) values(target,me,'pending') on conflict do nothing;
 elsif action='cancel' then
   delete from public.alliance_people where aid=target and player=me and rank='pending';
 elsif action in ('accept','decline') and myrank in ('owner','officer') then
   delete from public.alliance_people where id=target and aid=clan and rank='pending' returning player into person;
   if not found then raise exception 'Request no longer available.'; end if;
   if action='accept' then
     delete from public.alliance_people where player=person and rank='pending';
     insert into public.alliance_people(aid,player,rank) values(clan,person,'member');
   end if;
 elsif action in ('promote','demote') and myrank='owner' then
   update public.alliance_people set rank=case when action='promote' then 'officer' else 'member' end
   where aid=clan and id=target and rank in ('member','officer');
 elsif action='leave' and myrank in ('member','officer') then
   delete from public.alliance_people where player=me and aid=clan;
 elsif action='disband' and myrank='owner' then
   delete from public.alliances where id=clan;
 elsif action is distinct from 'view' then raise exception 'Action unavailable for your role.';
 end if;

 select aid,rank into clan,myrank from public.alliance_people where player=me and rank<>'pending';
 if clan is null then
   with matches as (
     select a.id,a.name,count(p.id) filter(where p.rank<>'pending') as members,
       coalesce(bool_or(p.player=me),false) as requested
     from public.alliances a left join public.alliance_people p on p.aid=a.id
     where action='create' or strpos(lower(a.name),lower(coalesce(label,'')))>0
     group by a.id
   ), batch as (select * from matches order by requested desc,lower(name),id limit 25 offset (greatest(page_no,1)::bigint-1)*25)
   select jsonb_build_object('total',(select count(*) from matches),'list',coalesce(jsonb_agg(batch order by requested desc,lower(name),id),'[]')) into directory from batch;
   return directory;
 end if;

 return jsonb_build_object('name',(select name from public.alliances where id=clan),'role',myrank,
 'people',(select jsonb_agg(jsonb_build_object('id',p.id,'role',p.rank,'mine',p.player=me,
 'name',left(coalesce(nullif(btrim(u.raw_user_meta_data->>'in_game_name'),''),s.save_data->>'ownerName','Unnamed player'),32),
 'xp',case when s.save_data->>'playerXP' ~ '^[0-9]{1,15}$' then (s.save_data->>'playerXP')::bigint
 when jsonb_typeof(s.save_data->'completedMissions')='array' then jsonb_array_length(s.save_data->'completedMissions')*75 else 0 end)
 order by case p.rank when 'owner' then 0 when 'officer' then 1 else 2 end,p.since)
 from public.alliance_people p join auth.users u on u.id=p.player left join public.player_saves s on s.user_id=p.player
 where p.aid=clan and (p.rank<>'pending' or myrank in ('owner','officer'))),
 'raids',coalesce((select jsonb_agg(r order by created_at desc) from (
   select distinct h.id,h.attacker_name,h.defender_name,h.attacker_won,h.created_at
   from public.alliance_people p join public.raid_reports h on (h.attacker=p.player or h.defender=p.player)
   where p.aid=clan and p.rank<>'pending' and h.created_at>=p.since order by h.created_at desc limit 50
 ) r),'[]'));
end;
$guild$;
revoke all on function public.alliance_window(text,uuid,text,integer) from public,anon;
grant execute on function public.alliance_window(text,uuid,text,integer) to authenticated;
commit;
