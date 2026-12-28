-- FoodDay V0.2.0 DB-C LOCAL CANDIDATE ONLY. Fresh disposable database after 001. Not a production migration.
-- Design only until separately approved for formal Supabase execution.
-- This migration does not alter 001_user_settings.sql.
begin;

-- Isolated database roles only. Name collision is an error, not a reason to reuse a role.
create role fd_request_writer nologin noinherit nosuperuser nocreatedb nocreaterole noreplication nobypassrls;
create role fd_draft_writer nologin noinherit nosuperuser nocreatedb nocreaterole noreplication nobypassrls;
grant usage on schema public, auth to fd_request_writer, fd_draft_writer;
grant execute on function auth.uid() to fd_request_writer, fd_draft_writer;

-- Trusted adapter only: inherits authenticated read policies, never the reverse.
create role fd_sync nologin inherit nosuperuser nocreatedb nocreaterole noreplication nobypassrls;
grant authenticated to fd_sync;
create domain public.fd_qty as numeric check (value between 0 and 1.7976931348623157e308);

create function public.foodday_exact_unit(u text) returns boolean
language sql immutable strict security invoker set search_path = '' as $$
  select u in ('克','千克','毫升','升','L','标准大勺','标准小勺','瓶','g','kg','斤','两',
               'ml','l','大勺','小勺','个','片','根','瓣','把','块','张','条','包')
$$;
revoke all on function public.foodday_exact_unit(text) from public, anon;
grant execute on function public.foodday_exact_unit(text) to authenticated;

create table public.ingredients (
  id text primary key,
  local_key text not null check (btrim(local_key)<>''),
  unique nulls not distinct(owner_id, local_key),
  check (id = case when owner_id is null then local_key else owner_id::text || ':' || local_key end),
  scope text not null default 'private' check (scope in ('public','private')),
  owner_id uuid default auth.uid() references auth.users(id) on delete restrict,
  canonical_name text not null check (length(btrim(canonical_name)) > 0),
  category text not null check (length(btrim(category)) > 0),
  base_unit text not null check (length(btrim(base_unit)) > 0),
  version integer not null default 1 check (version > 0),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check ((scope = 'public' and owner_id is null) or (scope = 'private' and owner_id is not null)),
  unique (id, owner_id)
);

create table public.ingredient_aliases (
  id uuid primary key default gen_random_uuid(),
  ingredient_id text not null,
  ingredient_owner_id uuid default auth.uid(),
  position integer not null check(position>=0),
  alias text not null check (length(btrim(alias)) > 0),
  alias_normalized text not null check (length(alias_normalized) > 0),
  created_at timestamptz not null default now(),
  unique nulls not distinct (ingredient_id, ingredient_owner_id, alias_normalized)
);

create table public.recipes (
  id text primary key,
  local_key text not null check (btrim(local_key)<>''),
  unique nulls not distinct(owner_id, local_key),
  check (id = case when owner_id is null then local_key else owner_id::text || ':' || local_key end),
  seed_group text not null check (btrim(seed_group)<>''),
  legacy_id integer not null default 0 check (legacy_id >= 0),
  scope text not null default 'private' check (scope in ('public','private')),
  owner_id uuid default auth.uid() references auth.users(id) on delete restrict,
  source_recipe_id text,
  name text not null check (length(btrim(name)) > 0),
  description text not null default '',
  category text not null check (length(btrim(category)) > 0),
  base_servings smallint not null check (base_servings between 1 and 99),
  minutes bigint not null check (minutes between 1 and 9007199254740991),
  difficulty text not null check (difficulty in ('easy','medium')),
  steps jsonb not null check (jsonb_typeof(steps) = 'array' and jsonb_array_length(steps) > 0),
  cover jsonb not null default '{}'::jsonb,
  nutrition jsonb not null default '{}'::jsonb,
  seed_version text not null check (length(btrim(seed_version)) > 0),
  archived_at timestamptz,
  version integer not null default 1 check (version > 0),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check ((scope = 'public' and owner_id is null) or (scope = 'private' and owner_id is not null)),
  unique (id, owner_id)
);

create table public.recipe_ingredients (
  id uuid primary key default gen_random_uuid(),
  recipe_id text not null references public.recipes(id) on delete cascade,
  recipe_owner_id uuid default auth.uid(),
  ingredient_id text not null,
  ingredient_owner_id uuid default auth.uid(),
  display_name text not null check(btrim(display_name)<>''),
  quantity public.fd_qty,
  unit text not null check (length(btrim(unit)) > 0),
  scaling_rule text not null check (scaling_rule in ('linear','fixed','to_taste')),
  is_seasoning boolean not null default false,
  note text,
  display_order integer not null check (display_order >= 0),
  unique nulls not distinct (recipe_id, recipe_owner_id, display_order),
  check (quantity is null or quantity >= 0),
  check (scaling_rule = 'to_taste' or quantity is not null)
);

create table public.recipe_tags (
  id uuid primary key default gen_random_uuid(),
  recipe_id text not null references public.recipes(id) on delete cascade,
  recipe_owner_id uuid default auth.uid(),
  position integer not null check(position>=0),
  tag text not null check (length(btrim(tag)) > 0),
  created_at timestamptz not null default now(),
  unique nulls not distinct (recipe_id, recipe_owner_id, tag)
);

create table public.favorites (
  owner_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  recipe_id text not null references public.recipes(id) on delete cascade,
  recipe_owner_id uuid,
  created_at timestamptz not null default now(),
  primary key (owner_id, recipe_id),
  foreign key (owner_id) references auth.users(id) on delete cascade
);

create table public.meal_plans (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  client_uuid uuid not null,
  local_id uuid not null, unique(owner_id,local_id),
  name text not null check (btrim(name)<>''),
  ordinal bigint generated always as identity,
  meal_date date not null,
  meal_type text not null check (meal_type in ('breakfast','lunch','dinner','other')),
  people smallint not null check (people between 1 and 99),
  appetite_factor numeric not null check (appetite_factor in (0.80,1.00,1.20)),
  status text not null default 'draft' check (status in ('draft','planned','shopping','ready','completed','cancelled')),
  version integer not null default 1 check (version > 0),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (owner_id, client_uuid),
  unique (id, owner_id)
);

create table public.meal_plan_items (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  meal_plan_id uuid not null,
  recipe_id text not null,
  recipe_owner_id uuid default auth.uid(),
  position integer not null check(position>=0), unique(meal_plan_id,position),
  amounts jsonb not null check(jsonb_typeof(amounts)='array' and jsonb_array_length(amounts)>0),
  legacy_people smallint check(legacy_people between 1 and 99),
  legacy_appetite numeric check(legacy_appetite in (0.8,1,1.2)),
  added_at timestamptz not null default now(),
  portion_factor numeric not null check (portion_factor in (0.75,1.00,1.25)),
  overrides jsonb not null default '{}'::jsonb check (jsonb_typeof(overrides) = 'object'),
  recipe_snapshot jsonb not null check (jsonb_typeof(recipe_snapshot) = 'object'),
  unique (meal_plan_id, recipe_id),
  foreign key (meal_plan_id, owner_id) references public.meal_plans(id, owner_id) on delete cascade
);

create table public.shopping_lists (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  meal_plan_id uuid not null,
  status text not null default 'open' check (status in ('open','archived')),
  cleared_signature text,
  codec smallint not null default 1 check(codec=1),
  inventory_deduct_enabled boolean not null default false,
  version integer not null default 1 check (version > 0),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (owner_id, meal_plan_id),
  unique (id, owner_id),
  foreign key (meal_plan_id, owner_id) references public.meal_plans(id, owner_id) on delete cascade
);

create table public.shopping_list_items (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  list_id uuid not null,
  position integer not null check(position>=0),unique(list_id,position),
  item_key text not null check (length(btrim(item_key)) > 0),
  item_type text not null check (item_type in ('recipe','extra')),
  ingredient_id text,
  ingredient_owner_id uuid,
  name_snapshot text not null check (length(btrim(name_snapshot)) > 0),
  unit text not null check (length(btrim(unit)) > 0),
  required_qty public.fd_qty,
  available_qty_snapshot public.fd_qty,
  suggested_qty public.fd_qty,
  planned_qty public.fd_qty,
  checked boolean not null default false,
  source_recipe_ids text[] not null default '{}',
  source_snapshot jsonb not null default '[]'::jsonb check (jsonb_typeof(source_snapshot) = 'array'),
  signature text not null check (length(signature) > 0),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (list_id, item_key),
  foreign key (list_id, owner_id) references public.shopping_lists(id, owner_id) on delete cascade,
  check (required_qty is null or required_qty >= 0),
  check (available_qty_snapshot is null or available_qty_snapshot >= 0),
  check (suggested_qty is null or suggested_qty >= 0),
  check (planned_qty is null or planned_qty >= 0),
  check (planned_qty is null or planned_qty < 'Infinity'::numeric),
  check ((item_type = 'recipe' and ingredient_id is not null) or
         (item_type = 'extra' and ingredient_id is null and ingredient_owner_id is null
          and cardinality(source_recipe_ids) = 0 and source_snapshot = '[]'::jsonb
          and required_qty is null and available_qty_snapshot is null
          and suggested_qty is not null and suggested_qty > 0 and suggested_qty < 'Infinity'::numeric
          and public.foodday_exact_unit(unit)))
);

create table public.operation_requests (
  owner_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  operation_type text not null check (length(btrim(operation_type)) > 0),
  idempotency_key text not null check (length(btrim(idempotency_key)) > 0),
  payload_hash text not null check (length(btrim(payload_hash)) > 0),
  result_reference text,
  status text not null default 'started' check (status in ('started','succeeded','failed')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  primary key (owner_id, operation_type, idempotency_key)
);

create index meal_plans_owner_date_idx on public.meal_plans(owner_id, meal_date);
create index meal_plan_items_plan_idx on public.meal_plan_items(owner_id, meal_plan_id);
create index shopping_list_items_list_idx on public.shopping_list_items(owner_id, list_id);
create unique index recipes_public_legacy_id_unique on public.recipes(legacy_id) where scope='public';
create index recipes_owner_idx on public.recipes(owner_id, updated_at desc);
create index recipe_ingredients_ingredient_idx on public.recipe_ingredients(ingredient_id, ingredient_owner_id);

create function public.foodday_touch_updated_at() returns trigger
language plpgsql security invoker set search_path = '' as $$
begin
  if new.owner_id is distinct from old.owner_id then
    raise exception 'foodday_owner_immutable';
  end if;
  if new.created_at is distinct from old.created_at then
    raise exception 'foodday_created_at_immutable';
  end if;
  if tg_table_name in ('ingredients','recipes') then
    if new.id is distinct from old.id then
      raise exception 'foodday_id_immutable';
    end if;
    if new.scope is distinct from old.scope then
      raise exception 'foodday_scope_immutable';
    end if;
  end if;
  if tg_table_name in ('meal_plans','shopping_lists') then
    if new.version <> old.version + 1 then
      raise exception 'foodday_version_conflict';
    end if;
  end if;
  new.updated_at := now();
  return new;
end $$;

create function public.foodday_check_recipe_reference() returns trigger
language plpgsql security invoker set search_path = '' as $$
begin
  if not exists (
    select 1 from public.recipes r
    where r.id = new.recipe_id and r.archived_at is null
      and ((new.recipe_owner_id is null and r.scope = 'public' and r.owner_id is null)
        or (new.recipe_owner_id is not null and r.scope = 'private' and r.owner_id = new.recipe_owner_id))
      and (r.scope = 'public' or r.owner_id = (select auth.uid()))
  ) then raise exception 'foodday_recipe_reference_denied'; end if;
  return new;
end $$;

create function public.foodday_check_ingredient_reference() returns trigger
language plpgsql security invoker set search_path = '' as $$
begin
  if not exists (
    select 1 from public.ingredients i
    where i.id = new.ingredient_id
      and i.owner_id is not distinct from new.ingredient_owner_id
      and ((i.scope = 'public' and i.owner_id is null) or (i.scope = 'private' and i.owner_id = (select auth.uid())))
  ) then raise exception 'foodday_ingredient_reference_denied'; end if;
  return new;
end $$;

-- Normal users archive private templates. A physical purge cascades only template dependants.
create function public.foodday_recipe_cleanup() returns trigger
language plpgsql security invoker set search_path = '' as $$
begin
  delete from public.favorites where recipe_id = old.id and recipe_owner_id = old.owner_id
    and owner_id = old.owner_id;
  return new;
end $$;

create function public.fd_recipe(ref text, who uuid) returns jsonb
language plpgsql stable security invoker set search_path = '' as $$
declare r public.recipes%rowtype; foods jsonb; labels jsonb;
begin
    select * into r from public.recipes x where x.id=ref and x.owner_id is not distinct from who
      and x.archived_at is null and (x.scope='public' or x.owner_id=auth.uid());
    if not found then raise exception 'foodday_recipe_not_found'; end if;
    select jsonb_agg(jsonb_build_object(
      'ingredientId', i.local_key, 'name', ri.display_name, 'quantity', ri.quantity, 'unit', ri.unit,
      'aliases', coalesce((select jsonb_agg(a.alias order by a.position, a.alias)
         from public.ingredient_aliases a where a.ingredient_id = i.id
           and a.ingredient_owner_id is not distinct from i.owner_id), '[]'::jsonb),
      'scalingRule', ri.scaling_rule, 'isSeasoning', ri.is_seasoning,
      'note', ri.note, 'displayOrder', ri.display_order) order by ri.display_order)
      into foods from public.recipe_ingredients ri
      left join public.ingredients i on i.id = ri.ingredient_id
        and i.owner_id is not distinct from ri.ingredient_owner_id
      where ri.recipe_id = r.id and ri.recipe_owner_id is not distinct from r.owner_id;
    if foods is null or exists (select from jsonb_array_elements(foods) f where f->>'ingredientId' is null)
      then raise exception 'foodday_incomplete_ingredients'; end if;
    select coalesce(jsonb_agg(t.tag order by t.position,t.tag), '[]'::jsonb) into labels
      from public.recipe_tags t where t.recipe_id = r.id and t.recipe_owner_id is not distinct from r.owner_id;
    return jsonb_build_object(
      'id',r.local_key,'seedGroup',r.seed_group, 'legacyId',r.legacy_id, 'ownerId',r.owner_id, 'scope',r.scope,
      'name',r.name, 'category',r.category, 'description',r.description, 'tags',labels,
      'sourceRecipeId',r.source_recipe_id, 'seedVersion',r.seed_version, 'archivedAt',r.archived_at,
      'baseServings',r.base_servings, 'minutes',r.minutes, 'difficulty',r.difficulty,
      'steps',r.steps, 'cover',r.cover, 'nutrition',r.nutrition, 'ingredients',foods);
end $$;
revoke all on function public.fd_recipe(text,uuid) from public, anon;
grant execute on function public.fd_recipe(text,uuid) to authenticated;

-- Fetch the template only on creation. No client-provided snapshot is accepted.
create function public.foodday_guard_dish() returns trigger
language plpgsql security invoker set search_path = '' as $$
declare
  k text;
  v jsonb;
begin
  if tg_op = 'INSERT' then
    new.recipe_snapshot := public.fd_recipe(new.recipe_id,new.recipe_owner_id);
  elsif (to_jsonb(new) - 'portion_factor' - 'overrides' - 'amounts' - 'legacy_people' - 'legacy_appetite') is distinct from
        (to_jsonb(old) - 'portion_factor' - 'overrides' - 'amounts' - 'legacy_people' - 'legacy_appetite') then
    raise exception 'foodday_snapshot_immutable';
  end if;
  if jsonb_typeof(new.overrides) is distinct from 'object' then raise exception 'foodday_invalid_override'; end if;
  for k,v in select * from jsonb_each(new.overrides) loop
    if jsonb_typeof(v) is distinct from 'object' then raise exception 'foodday_invalid_override'; end if;
    if (v - 'quantity' - 'unit') <> '{}'::jsonb or jsonb_typeof(v->'quantity') is distinct from 'number'
       or jsonb_typeof(v->'unit') is distinct from 'string' or not public.foodday_exact_unit(v->>'unit')
       or not exists (select from jsonb_array_elements(new.recipe_snapshot->'ingredients') f
                      where f->>'ingredientId' = k) then raise exception 'foodday_invalid_override'; end if;
    if (v->>'quantity')::numeric not between 0 and 1.7976931348623157e308 then
      raise exception 'foodday_invalid_override';
    end if;
  end loop;
  return new;
end $$;
revoke all on function public.foodday_guard_dish() from public, anon, authenticated;

create function public.foodday_get_or_create_operation(
  p_operation_type text,
  p_idempotency_key text,
  p_payload_hash text
) returns table (
  owner_id uuid,
  operation_type text,
  idempotency_key text,
  payload_hash text,
  result_reference text,
  status text,
  created_at timestamptz,
  updated_at timestamptz,
  replayed boolean
)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_owner uuid := (select auth.uid());
  v_row public.operation_requests;
  v_replayed boolean := false;
begin
  if v_owner is null then raise exception 'foodday_auth_required'; end if;
  if coalesce(p_operation_type,'') !~ '[^[:space:]]'
     or coalesce(p_idempotency_key,'') !~ '[^[:space:]]'
     or coalesce(p_payload_hash,'') !~ '[^[:space:]]' then
    raise exception 'foodday_invalid_operation_request';
  end if;
  insert into public.operation_requests(owner_id, operation_type, idempotency_key, payload_hash, status)
  values (v_owner, p_operation_type, p_idempotency_key, p_payload_hash, 'started')
  on conflict on constraint operation_requests_pkey do nothing
  returning * into v_row;
  if not found then
    select orq.* into v_row from public.operation_requests as orq
    where orq.owner_id = v_owner and orq.operation_type = p_operation_type and orq.idempotency_key = p_idempotency_key
    for update;
    if v_row.payload_hash is distinct from p_payload_hash then
      raise exception 'foodday_idempotency_conflict';
    end if;
    if v_row.status = 'failed' then
      update public.operation_requests
      set status = 'started', result_reference = null, updated_at = now()
      where public.operation_requests.owner_id = v_owner and public.operation_requests.operation_type = p_operation_type and public.operation_requests.idempotency_key = p_idempotency_key
      returning public.operation_requests.* into v_row;
    else
      v_replayed := true;
    end if;
  end if;
  return query select v_row.owner_id, v_row.operation_type, v_row.idempotency_key,
    v_row.payload_hash, v_row.result_reference, v_row.status, v_row.created_at, v_row.updated_at, v_replayed;
end $$;

create function public.foodday_finish_operation(
  p_operation_type text,
  p_idempotency_key text,
  p_payload_hash text,
  p_status text,
  p_result_reference text default null
) returns public.operation_requests
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_owner uuid := (select auth.uid());
  v_row public.operation_requests;
begin
  if v_owner is null then raise exception 'foodday_auth_required'; end if;
  if coalesce(p_operation_type,'') !~ '[^[:space:]]' or coalesce(p_idempotency_key,'') !~ '[^[:space:]]'
     or coalesce(p_payload_hash,'') !~ '[^[:space:]]' then raise exception 'foodday_invalid_operation_request'; end if;
  if p_status is null or p_status not in ('succeeded','failed') then raise exception 'foodday_invalid_operation_status'; end if;
  if (p_status = 'succeeded' and coalesce(p_result_reference,'') !~ '[^[:space:]]')
     or (p_status = 'failed' and p_result_reference is not null) then raise exception 'foodday_invalid_operation_result'; end if;
  select orq.* into v_row from public.operation_requests as orq
  where orq.owner_id = v_owner and orq.operation_type = p_operation_type and orq.idempotency_key = p_idempotency_key
  for update;
  if not found then raise exception 'foodday_operation_not_found'; end if;
  if v_row.payload_hash is distinct from p_payload_hash then raise exception 'foodday_idempotency_conflict'; end if;
  if v_row.status = 'succeeded' then
    if p_status <> 'succeeded' or v_row.result_reference is distinct from p_result_reference then
      raise exception 'foodday_result_conflict';
    end if;
    return v_row;
  end if;
  if v_row.status <> 'started' then raise exception 'foodday_operation_not_started'; end if;
  update public.operation_requests
  set status = p_status, result_reference = p_result_reference, updated_at = now()
  where public.operation_requests.owner_id = v_owner and public.operation_requests.operation_type = p_operation_type and public.operation_requests.idempotency_key = p_idempotency_key
  returning public.operation_requests.* into v_row;
  return v_row;
end $$;

-- Narrow example business boundary: only creation of a draft, not general synchronization.
create function public.foodday_create_draft_once(
  p_key text, p_local uuid, p_name text, p_client uuid, p_date date, p_type text, p_people integer, p_factor numeric
) returns uuid language plpgsql security definer set search_path = '' as $$
declare
  v_hash text;
  v_request record;
  v_id uuid;
begin
  if (select auth.uid()) is null then raise exception 'foodday_auth_required'; end if;
  if p_local is null or nullif(btrim(p_name),'') is null or p_client is null or p_date is null or not isfinite(p_date) or p_type is null
     or p_type not in ('breakfast','lunch','dinner','other') or p_people is null or p_people not between 1 and 99
     or p_factor is null or p_factor not in (0.8,1,1.2) then raise exception 'foodday_invalid_draft'; end if;
  v_hash := encode(sha256(convert_to(jsonb_build_array(p_local,p_name,p_client, p_date - date '2000-01-01',
                      p_type,p_people,(p_factor*100)::integer)::text, 'UTF8')), 'hex');
  select * into strict v_request from public.foodday_get_or_create_operation('draft.create.v2',p_key,v_hash);
  if v_request.replayed then
    if v_request.status <> 'succeeded' then raise exception 'foodday_in_progress'; end if;
    return v_request.result_reference::uuid;
  end if;
  insert into public.meal_plans(local_id,name,client_uuid,meal_date,meal_type,people,appetite_factor)
    values (p_local,p_name,p_client,p_date,p_type,p_people,p_factor) returning id into v_id;
  perform public.foodday_finish_operation('draft.create.v2',p_key,v_hash,'succeeded',v_id::text);
  return v_id;
end $$;

create trigger ingredients_touch before update on public.ingredients for each row execute function public.foodday_touch_updated_at();
create trigger recipes_touch before update on public.recipes for each row execute function public.foodday_touch_updated_at();
create trigger meal_plans_touch before update on public.meal_plans for each row execute function public.foodday_touch_updated_at();
create trigger shopping_lists_touch before update on public.shopping_lists for each row execute function public.foodday_touch_updated_at();
create trigger operation_requests_touch before update on public.operation_requests for each row execute function public.foodday_touch_updated_at();
create trigger favorites_recipe_check before insert or update on public.favorites for each row execute function public.foodday_check_recipe_reference();
create trigger recipe_ingredients_recipe_check before insert or update on public.recipe_ingredients for each row execute function public.foodday_check_recipe_reference();
create trigger recipe_tags_recipe_check before insert or update on public.recipe_tags for each row execute function public.foodday_check_recipe_reference();
create trigger ingredient_aliases_ingredient_check before insert or update on public.ingredient_aliases for each row execute function public.foodday_check_ingredient_reference();
create trigger recipe_ingredients_ingredient_check before insert or update on public.recipe_ingredients for each row execute function public.foodday_check_ingredient_reference();
create trigger shopping_items_ingredient_check before insert or update on public.shopping_list_items for each row when (new.item_type = 'recipe') execute function public.foodday_check_ingredient_reference();
create trigger meal_item_guard before insert or update on public.meal_plan_items for each row execute function public.foodday_guard_dish();
create trigger recipe_cleanup after update of archived_at on public.recipes for each row
  when (old.scope='private' and old.archived_at is null and new.archived_at is not null)
  execute function public.foodday_recipe_cleanup();

alter table public.ingredients enable row level security;
alter table public.ingredients force row level security;
alter table public.ingredient_aliases enable row level security;
alter table public.ingredient_aliases force row level security;
alter table public.recipes enable row level security;
alter table public.recipes force row level security;
alter table public.recipe_ingredients enable row level security;
alter table public.recipe_ingredients force row level security;
alter table public.recipe_tags enable row level security;
alter table public.recipe_tags force row level security;
alter table public.favorites enable row level security;
alter table public.favorites force row level security;
alter table public.meal_plans enable row level security;
alter table public.meal_plans force row level security;
alter table public.meal_plan_items enable row level security;
alter table public.meal_plan_items force row level security;
alter table public.shopping_lists enable row level security;
alter table public.shopping_lists force row level security;
alter table public.shopping_list_items enable row level security;
alter table public.shopping_list_items force row level security;
alter table public.operation_requests enable row level security;
alter table public.operation_requests force row level security;

revoke all on public.ingredients, public.ingredient_aliases, public.recipes, public.recipe_ingredients, public.recipe_tags, public.favorites, public.meal_plans, public.meal_plan_items, public.shopping_lists, public.shopping_list_items, public.operation_requests from public, anon, authenticated;
grant select on public.ingredients, public.ingredient_aliases, public.recipes, public.recipe_ingredients, public.recipe_tags to anon, authenticated;
-- Only the isolated adapter may write core business rows. No direct plan INSERT.
grant insert(id,local_key,canonical_name,category,base_unit) on public.ingredients to fd_sync;
grant insert(id,local_key,seed_group,source_recipe_id,name,description,category,base_servings,minutes,difficulty,steps,cover,nutrition,seed_version),
 update(seed_group,name,description,category,base_servings,minutes,difficulty,steps,cover,nutrition,seed_version,archived_at,version) on public.recipes to fd_sync;
grant insert(recipe_id,recipe_owner_id,ingredient_id,ingredient_owner_id,display_name,quantity,unit,scaling_rule,is_seasoning,note,display_order),delete on public.recipe_ingredients to fd_sync;
grant insert(recipe_id,recipe_owner_id,tag,position),delete on public.recipe_tags to fd_sync;
grant insert(recipe_id,recipe_owner_id),delete on public.favorites to fd_sync;
grant update(name,meal_date,meal_type,people,appetite_factor,version),delete on public.meal_plans to fd_sync;
grant insert(meal_plan_id,recipe_id,recipe_owner_id,added_at,position,portion_factor,overrides,amounts,legacy_people,legacy_appetite),
 update(portion_factor,overrides,amounts,legacy_people,legacy_appetite),delete on public.meal_plan_items to fd_sync;
grant insert(meal_plan_id),update(cleared_signature,version) on public.shopping_lists to fd_sync;
grant insert(list_id,position,item_key,item_type,ingredient_id,ingredient_owner_id,name_snapshot,unit,required_qty,suggested_qty,planned_qty,checked,source_recipe_ids,source_snapshot,signature),delete on public.shopping_list_items to fd_sync;
grant select on public.operation_requests to authenticated;
grant select on public.favorites, public.meal_plans, public.meal_plan_items, public.shopping_lists, public.shopping_list_items to authenticated;
-- The two helpers are internal. Only the restricted draft writer and adapter can call them.
alter function public.foodday_get_or_create_operation(text,text,text) owner to fd_request_writer;
alter function public.foodday_finish_operation(text,text,text,text,text) owner to fd_request_writer;
alter function public.foodday_create_draft_once(text,uuid,text,uuid,date,text,integer,numeric) owner to fd_draft_writer;
revoke all on function public.foodday_get_or_create_operation(text,text,text),
  public.foodday_finish_operation(text,text,text,text,text),
  public.foodday_create_draft_once(text,uuid,text,uuid,date,text,integer,numeric) from public, anon, authenticated;
grant execute on function public.foodday_get_or_create_operation(text,text,text),
  public.foodday_finish_operation(text,text,text,text,text) to fd_draft_writer, fd_sync;
grant execute on function public.foodday_create_draft_once(text,uuid,text,uuid,date,text,integer,numeric) to fd_sync;
grant select, insert(owner_id,operation_type,idempotency_key,payload_hash,status),
  update(status,result_reference,updated_at) on public.operation_requests to fd_request_writer;
grant select(id), insert(local_id,name,client_uuid,meal_date,meal_type,people,appetite_factor) on public.meal_plans to fd_draft_writer;
create policy fd_request_read on public.operation_requests for select to fd_request_writer using (owner_id=(select auth.uid()));
create policy fd_request_new on public.operation_requests for insert to fd_request_writer with check (owner_id=(select auth.uid()));
create policy fd_request_change on public.operation_requests for update to fd_request_writer
  using (owner_id=(select auth.uid())) with check (owner_id=(select auth.uid()));
create policy fd_draft_read on public.meal_plans for select to fd_draft_writer using (owner_id=(select auth.uid()));
create policy fd_draft_new on public.meal_plans for insert to fd_draft_writer with check (owner_id=(select auth.uid()));

create policy ingredients_read on public.ingredients for select to anon, authenticated using ((scope = 'public' and owner_id is null) or (scope = 'private' and owner_id = (select auth.uid())));
create policy ingredients_private_insert on public.ingredients for insert to authenticated with check (scope = 'private' and owner_id = (select auth.uid()));
create policy ingredients_private_update on public.ingredients for update to authenticated using (scope = 'private' and owner_id = (select auth.uid())) with check (scope = 'private' and owner_id = (select auth.uid()));
create policy ingredients_private_delete on public.ingredients for delete to authenticated using (scope = 'private' and owner_id = (select auth.uid()));

create policy aliases_read on public.ingredient_aliases for select to anon, authenticated using (exists (select 1 from public.ingredients i where i.id=ingredient_id and i.owner_id is not distinct from ingredient_owner_id and ((i.scope='public' and i.owner_id is null) or (i.scope='private' and i.owner_id=(select auth.uid())))));
create policy aliases_private_insert on public.ingredient_aliases for insert to authenticated with check (ingredient_owner_id=(select auth.uid()) and exists (select 1 from public.ingredients i where i.id=ingredient_id and i.owner_id=(select auth.uid()) and i.scope='private'));
create policy aliases_private_update on public.ingredient_aliases for update to authenticated using (ingredient_owner_id=(select auth.uid())) with check (ingredient_owner_id=(select auth.uid()));
create policy aliases_private_delete on public.ingredient_aliases for delete to authenticated using (ingredient_owner_id=(select auth.uid()));

create policy recipes_read on public.recipes for select to anon, authenticated using ((scope='public' and owner_id is null and archived_at is null) or (scope='private' and owner_id=(select auth.uid())));
create policy recipes_private_insert on public.recipes for insert to authenticated with check (scope='private' and owner_id=(select auth.uid()));
create policy recipes_private_update on public.recipes for update to authenticated using (scope='private' and owner_id=(select auth.uid())) with check (scope='private' and owner_id=(select auth.uid()));

create policy recipe_ingredients_read on public.recipe_ingredients for select to anon, authenticated using (exists (select 1 from public.recipes r where r.id=recipe_id and r.owner_id is not distinct from recipe_owner_id and ((r.scope='public' and r.owner_id is null and r.archived_at is null) or (r.scope='private' and r.owner_id=(select auth.uid())))));
create policy recipe_ingredients_private_insert on public.recipe_ingredients for insert to authenticated with check (recipe_owner_id=(select auth.uid()));
create policy recipe_ingredients_private_update on public.recipe_ingredients for update to authenticated using (recipe_owner_id=(select auth.uid())) with check (recipe_owner_id=(select auth.uid()));
create policy recipe_ingredients_private_delete on public.recipe_ingredients for delete to authenticated
  using (recipe_owner_id=(select auth.uid()) and exists (select 1 from public.recipes r
    where r.id=recipe_id and r.owner_id=recipe_owner_id and r.archived_at is null));

create policy recipe_tags_read on public.recipe_tags for select to anon, authenticated using (exists (select 1 from public.recipes r where r.id=recipe_id and r.owner_id is not distinct from recipe_owner_id and ((r.scope='public' and r.owner_id is null and r.archived_at is null) or (r.scope='private' and r.owner_id=(select auth.uid())))));
create policy recipe_tags_private_insert on public.recipe_tags for insert to authenticated with check (recipe_owner_id=(select auth.uid()));
create policy recipe_tags_private_update on public.recipe_tags for update to authenticated using (recipe_owner_id=(select auth.uid())) with check (recipe_owner_id=(select auth.uid()));
create policy recipe_tags_private_delete on public.recipe_tags for delete to authenticated
  using (recipe_owner_id=(select auth.uid()) and exists (select 1 from public.recipes r
    where r.id=recipe_id and r.owner_id=recipe_owner_id and r.archived_at is null));

create policy favorites_own_read on public.favorites for select to authenticated using (owner_id=(select auth.uid()));
create policy favorites_own_insert on public.favorites for insert to authenticated with check (owner_id=(select auth.uid()));
create policy favorites_own_update on public.favorites for update to authenticated using (owner_id=(select auth.uid())) with check (owner_id=(select auth.uid()));
create policy favorites_own_delete on public.favorites for delete to authenticated using (owner_id=(select auth.uid()));

create policy meal_plans_own_all on public.meal_plans for all to authenticated using (owner_id=(select auth.uid())) with check (owner_id=(select auth.uid()));
create policy meal_plan_items_own_all on public.meal_plan_items for all to authenticated using (owner_id=(select auth.uid())) with check (owner_id=(select auth.uid()));
create policy shopping_lists_own_all on public.shopping_lists for all to authenticated using (owner_id=(select auth.uid())) with check (owner_id=(select auth.uid()));
create policy shopping_items_own_all on public.shopping_list_items for all to authenticated using (owner_id=(select auth.uid())) with check (owner_id=(select auth.uid()));
create policy operation_requests_own_read on public.operation_requests for select to authenticated using (owner_id=(select auth.uid()));

revoke all on function public.foodday_touch_updated_at() from public, anon, authenticated;
revoke all on function public.foodday_check_recipe_reference() from public, anon, authenticated;
revoke all on function public.foodday_check_ingredient_reference() from public, anon, authenticated;
revoke all on function public.foodday_recipe_cleanup() from public, anon, authenticated;

commit;





