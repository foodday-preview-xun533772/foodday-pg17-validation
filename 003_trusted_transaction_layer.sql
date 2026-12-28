-- FoodDay V0.2.0 DB-D-R3-I trusted transaction layer.
-- Independent local candidate only. Apply after 001_user_settings.sql and 002_db_d_r3_i_candidate.sql
-- in a disposable synthetic database. Never apply to the formal project without separate approval.
begin;

create function public.foodday_begin_request(p_request jsonb)
returns table(
  owner_id uuid,
  operation_type text,
  idempotency_key text,
  payload_hash text,
  result_reference text,
  status text,
  replayed boolean
)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_owner uuid := (select auth.uid());
  v_key text;
  v_op text;
  v_hash text;
  v_row record;
begin
  if v_owner is null then raise exception 'foodday_auth_required'; end if;
  if p_request is null or jsonb_typeof(p_request) <> 'object' then
    raise exception 'foodday_invalid_request_type';
  end if;
  if jsonb_typeof(p_request->'key') <> 'string'
     or jsonb_typeof(p_request->'op') <> 'string' then
    raise exception 'foodday_invalid_request_type';
  end if;
  v_key := btrim(p_request->>'key');
  v_op := btrim(p_request->>'op');
  if v_key = '' or v_op = '' then raise exception 'foodday_invalid_request_shape'; end if;
  if v_op not in ('create','recipe','favorite','archive','add','legacy','remove','override','portion','settings','mark','extra','removeExtra','clear','delete') then
    raise exception 'foodday_unknown_operation';
  end if;
  -- jsonb text is canonical for object-key order; array order remains significant.
  v_hash := encode(sha256(convert_to(p_request::text, 'UTF8')), 'hex');
  select * into v_row from public.foodday_get_or_create_operation('sync.v2', v_key, v_hash);
  return query select v_owner, 'sync.v2', v_key, v_hash, v_row.result_reference, v_row.status, v_row.replayed;
end $$;

create function public.foodday_create_draft(
  p_local uuid, p_name text, p_client uuid, p_date date, p_type text, p_people integer, p_factor numeric
) returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_owner uuid := (select auth.uid());
  v_id uuid;
begin
  if v_owner is null then raise exception 'foodday_auth_required'; end if;
  if p_local is null or p_client is null or nullif(btrim(p_name),'') is null
     or p_date is null or p_type not in ('breakfast','lunch','dinner','other')
     or p_people is null or p_people not between 1 and 99
     or p_factor is null or p_factor not in (0.8,1,1.2) then
    raise exception 'foodday_invalid_draft';
  end if;
  insert into public.meal_plans(local_id,name,client_uuid,meal_date,meal_type,people,appetite_factor)
    values(p_local,p_name,p_client,p_date,p_type,p_people,p_factor)
    returning id into v_id;
  insert into public.shopping_lists(meal_plan_id)
    values(v_id);
  return jsonb_build_object('id',v_id,'version',1);
end $$;

create function public.foodday_set_favorite(p_recipe_id text, p_enabled boolean)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_owner uuid := (select auth.uid());
  v_id text;
  v_recipe_owner uuid;
begin
  if v_owner is null then raise exception 'foodday_auth_required'; end if;
  if p_recipe_id is null or btrim(p_recipe_id) = '' or p_enabled is null then
    raise exception 'foodday_invalid_favorite';
  end if;
  select r.id, r.owner_id into v_id, v_recipe_owner
  from public.recipes r
  where (r.id = p_recipe_id or (r.owner_id = v_owner and r.local_key = p_recipe_id))
    and r.archived_at is null
    and ((r.scope = 'public' and r.owner_id is null) or (r.scope = 'private' and r.owner_id = v_owner))
  order by (r.id = p_recipe_id) desc
  limit 1;
  if v_id is null then raise exception 'foodday_recipe_not_found'; end if;
  if p_enabled then
    insert into public.favorites(recipe_id,recipe_owner_id)
      values(v_id,v_recipe_owner) on conflict do nothing;
  else
    delete from public.favorites where owner_id=v_owner and recipe_id=v_id;
  end if;
  return jsonb_build_object('id',p_recipe_id,'enabled',p_enabled);
end $$;

create function public.foodday_archive_private_recipe(p_recipe_id text, p_expected integer)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_owner uuid := (select auth.uid());
  v_id text;
  v_version integer;
begin
  if v_owner is null then raise exception 'foodday_auth_required'; end if;
  if p_recipe_id is null or btrim(p_recipe_id) = '' or p_expected is null or p_expected < 1 then
    raise exception 'foodday_invalid_archive';
  end if;
  select r.id into v_id
  from public.recipes r
  where (r.id = p_recipe_id or (r.owner_id=v_owner and r.local_key=p_recipe_id))
    and r.scope='private' and r.owner_id=v_owner and r.archived_at is null
  order by (r.id=p_recipe_id) desc limit 1;
  if v_id is null then raise exception 'foodday_recipe_not_found'; end if;
  update public.recipes
     set archived_at=now(), version=version+1
   where id=v_id and owner_id=v_owner and version=p_expected and archived_at is null
   returning version into v_version;
  if v_version is null then raise exception 'foodday_version_conflict'; end if;
  -- The archive trigger also enforces the cleanup boundary; this explicit delete
  -- keeps the invariant visible at the trusted entry point.
  delete from public.favorites where owner_id=v_owner and recipe_id=v_id;
  return jsonb_build_object('id',p_recipe_id,'version',v_version);
end $$;

alter function public.foodday_begin_request(jsonb) owner to fd_request_writer;
alter function public.foodday_create_draft(uuid,text,uuid,date,text,integer,numeric) owner to fd_sync;
alter function public.foodday_set_favorite(text,boolean) owner to fd_sync;
alter function public.foodday_archive_private_recipe(text,integer) owner to fd_sync;

revoke all on function public.foodday_begin_request(jsonb),
  public.foodday_create_draft(uuid,text,uuid,date,text,integer,numeric),
  public.foodday_set_favorite(text,boolean),
  public.foodday_archive_private_recipe(text,integer)
  from public, anon, authenticated;
grant insert(local_id,name,client_uuid,meal_date,meal_type,people,appetite_factor) on public.meal_plans to fd_sync;
 grant insert(meal_plan_id) on public.shopping_lists to fd_sync;
grant execute on function public.foodday_begin_request(jsonb) to fd_sync;
grant execute on function public.foodday_create_draft(uuid,text,uuid,date,text,integer,numeric) to fd_sync;
grant execute on function public.foodday_set_favorite(text,boolean) to fd_sync;
grant execute on function public.foodday_archive_private_recipe(text,integer) to fd_sync;

commit;





