-- Synthetic candidate only; on a fresh R3-I 001/002/003 database. No client role membership.
begin;
create role fd_api_owner nologin noinherit nosuperuser nobypassrls nocreatedb nocreaterole noreplication;
-- Tickets are observable through a successful RPC, not through raw client SELECT.
revoke select on public.operation_requests from authenticated;
revoke execute on function public.foodday_get_or_create_operation(text,text,text), public.foodday_create_draft_once(text,uuid,text,uuid,date,text,integer,numeric) from fd_sync;
create schema private;
revoke all on schema private from public,anon,authenticated;
grant usage on schema private to fd_sync,fd_api_owner;
grant usage on schema auth to fd_api_owner;
grant execute on function auth.uid() to fd_api_owner;

-- Pure validation helpers. Treat SQL NULL (missing property) as a validation failure.
create function private.require(ok boolean, reason text default 'shape') returns void
language plpgsql immutable security invoker set search_path = '' as $$
begin if ok is not true then raise exception '%',reason; end if; end $$;
create function private.fields(j jsonb, names text, partial boolean default false) returns void
language plpgsql immutable security invoker set search_path = '' as $$
declare keys text[]:=string_to_array(names,' ');
begin
 perform private.require(jsonb_typeof(j)='object');
 perform private.require(j-keys='{}' and j<>'{}' and (partial or j ?& keys));
end $$;
create function private.trimmed(s text) returns text language sql immutable security invoker set search_path = '' as $$
 select btrim(s,E' \t\n\r\f\013'||U&'\00A0\1680\2000\2001\2002\2003\2004\2005\2006\2007\2008\2009\200A\2028\2029\202F\205F\3000\FEFF') $$;
create function private.str(j jsonb) returns boolean language sql immutable security invoker set search_path = '' as $$
 select jsonb_typeof(j)='string' and private.trimmed(j#>>'{}')<>'' $$;
create function private.uid(j jsonb) returns boolean language sql immutable security invoker set search_path = '' as $$
 select private.str(j) and (j#>>'{}') ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' $$;
create function private.qty(j jsonb) returns numeric language plpgsql immutable security invoker set search_path = '' as $$
declare n numeric;
begin
 perform private.require(jsonb_typeof(j)='number'); n:=(j#>>'{}')::numeric;
 perform private.require(n between 0 and 1.7976931348623157e308 and (n::float8::text)::numeric=n,'quantity'); return n;
end $$;
create function private.whole(j jsonb,lo bigint,hi bigint) returns bigint language plpgsql immutable security invoker set search_path = '' as $$
declare n numeric:=private.qty(j);
begin perform private.require(n=trunc(n) and n between lo and hi); return n::bigint;end $$;
create function private.day(j jsonb) returns date language plpgsql immutable security invoker set search_path = '' as $$
begin
 perform private.require(private.str(j) and j#>>'{}' ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$','日期无效');return (j#>>'{}')::date;
exception when datetime_field_overflow or invalid_datetime_format then raise exception '日期无效';end $$;

-- Private templates: derive physical identities, preserve source, verify every stored field.
create function private.put_recipe(r jsonb, expected int) returns jsonb
language plpgsql security invoker set search_path = '' as $$
declare u uuid:=auth.uid(); rid text:=u::text||':'||(r->>'id'); f jsonb; ingredient text; k text; who uuid;
 pos int:=0; src text:=r->>'sourceRecipeId'; name0 text; un text; qty numeric; tag jsonb;
begin
 perform private.require(r->>'ownerId'=u::text,'owner');
 perform private.require(private.str(r->'id') and left(r->>'id',8)='private-' and private.uid(to_jsonb(substr(r->>'id',9))) and private.uid(r->'seedVersion'),'template_shape');
 perform private.require(r->>'category' in ('荤菜','素菜/蛋类','汤','主食') and r->>'seedGroup'=r->>'category' and r->>'difficulty' in ('easy','medium')
  and private.str(r->'name') and r->>'name'=private.trimmed(r->>'name') and jsonb_typeof(r->'description')='string' and r->>'description'=private.trimmed(r->>'description')
  and r->'cover'='{"status":"pending","path":null,"license":"pending","attribution":null}'::jsonb
  and r->'nutrition'='{"status":"missing","source":null,"perServing":{"kcal":null,"proteinG":null,"carbohydrateG":null,"fatG":null},"note":"暂无可靠营养数据"}'::jsonb
  and jsonb_typeof(r->'tags')='array' and jsonb_typeof(r->'steps')='array' and jsonb_typeof(r->'ingredients')='array','template_shape');
 perform private.require(jsonb_array_length(r->'ingredients')>0 and jsonb_array_length(r->'steps')>0
  and not exists(select from jsonb_array_elements(r->'steps') s where not private.str(s) or s#>>'{}'<>private.trimmed(s#>>'{}')),'template_shape');
 perform private.whole(r->'baseServings',1,99);perform private.whole(r->'minutes',1,9007199254740991);
 if src is not null then perform private.require(exists(select from public.recipes where id=src and scope='public' and archived_at is null),'template_shape');end if;
 if expected=0 then
  insert into public.recipes(id,local_key,source_recipe_id,name,description,category,base_servings,minutes,difficulty,steps,cover,nutrition,seed_version,seed_group)
   values(rid,r->>'id',src,r->>'name',r->>'description',r->>'category',(r->>'baseServings')::numeric,(r->>'minutes')::numeric,r->>'difficulty',r->'steps',r->'cover',r->'nutrition',r->>'seedVersion',r->>'seedGroup');
 else
  update public.recipes set name=r->>'name',description=r->>'description',category=r->>'category',base_servings=(r->>'baseServings')::numeric,
   minutes=(r->>'minutes')::numeric,difficulty=r->>'difficulty',steps=r->'steps',seed_version=r->>'seedVersion',seed_group=r->>'seedGroup',version=version+1
   where id=rid and owner_id=u and version=expected and archived_at is null and seed_version<>r->>'seedVersion' and source_recipe_id is not distinct from src;
  perform private.require(found,'version_conflict');
  delete from public.recipe_ingredients where recipe_id=rid;delete from public.recipe_tags where recipe_id=rid;
 end if;
 for f in select value from jsonb_array_elements(r->'ingredients') loop
  name0:=f->>'name';un:=f->>'unit';ingredient:=f->>'ingredientId';
  perform private.require(private.str(f->'name') and private.trimmed(name0)=name0 and (public.foodday_exact_unit(un) or un in ('适量','少许','勺','普通勺'))
   and jsonb_typeof(f->'isSeasoning')='boolean' and jsonb_typeof(f->'note') in ('null','string') and f->>'scalingRule' in ('fixed','linear','to_taste'),'template_shape');
  if un in ('少许','适量') then
   perform private.require(f->'quantity'='null' and f->>'scalingRule'='to_taste','template_shape');qty:=null;
  else qty:=private.qty(f->'quantity');perform private.require(qty>0 and f->>'scalingRule'<>'to_taste','template_shape'); end if;
  select i.id into k from public.ingredients i where i.scope='public' and i.canonical_name=name0;
  who:=null;
  if k is null then
   perform private.require(not exists(select from public.ingredient_aliases where alias=name0 and ingredient_owner_id is null) and ingredient='custom-'||lower(name0),'template_shape');
   who:=u;k:=u::text||':'||ingredient;
   insert into public.ingredients(id,local_key,canonical_name,category,base_unit) values(k,ingredient,name0,'其他',un) on conflict(id) do nothing;
  end if;
  perform private.require(not exists(select from public.recipe_ingredients where recipe_id=rid and ingredient_id=k),'template_shape');
  insert into public.recipe_ingredients(recipe_id,recipe_owner_id,ingredient_id,ingredient_owner_id,display_name,quantity,unit,scaling_rule,is_seasoning,note,display_order)
    values(rid,u,k,who,name0,qty,un,f->>'scalingRule',(f->>'isSeasoning')::boolean,f->>'note',pos);pos:=pos+1;
 end loop;
 pos:=0;
 for tag in select value from jsonb_array_elements(r->'tags') loop
  perform private.require(private.str(tag) and tag#>>'{}' !~ '[、,，[:space:]]','template_shape');
  insert into public.recipe_tags(recipe_id,recipe_owner_id,tag,position) values(rid,u,tag#>>'{}',pos);pos:=pos+1;
 end loop;
 perform private.require(public.fd_recipe(rid,u)=r,'template_loss');
 return jsonb_build_object('id',r->>'id','version',expected+1);
end $$;
-- Match the domain's positive 15 significant digit boundary; keep division unrounded.
create function private.clean(x float8) returns numeric language plpgsql immutable strict security invoker set search_path = '' as $$
declare bits bigint; exponent int; mantissa numeric; digits text; shift int; rounded bigint;
begin
 if x=0 then return 0;end if;
 perform private.require(x>0 and x<'Infinity'::float8,'quantity');
 -- JS toPrecision(15) rounds the actual binary64 number, not its shortest decimal string.
 -- Expand the positive significand times 2^exponent using exact integers; for negative
 -- powers, multiply by 5^(-exponent) and move the decimal point instead of dividing.
 bits:=('x'||encode(float8send(x),'hex'))::bit(64)::bigint;
 exponent:=(bits>>52)::int;
 mantissa:=bits & 4503599627370495;
 if exponent=0 then exponent:=1;else mantissa:=mantissa+4503599627370496;end if;
 exponent:=exponent-1075;
 digits:=trunc(mantissa*power(case when exponent<0 then 5::numeric else 2::numeric end,abs(exponent)::numeric))::text;
 shift:=length(digits)+least(exponent,0)-15;
 rounded:=left(digits||repeat('0',15),15)::bigint;
 if substr(digits,16,1)>='5' then rounded:=rounded+1;end if;
 return ((rounded::text||'e'||shift::text)::float8)::text::numeric;
end $$;
create function private.purchase(n numeric,unit text) returns numeric language sql immutable strict security invoker set search_path = '' as $$
 select case when not public.foodday_exact_unit(unit) then null when unit in ('瓶','个','片','根','瓣','把','块','张','条','包') then ceil(private.clean(n::float8)) else private.clean(n::float8) end $$;
create function private.amounts(snap jsonb,people int,appetite numeric,portion numeric,ov jsonb) returns jsonb
language plpgsql immutable security invoker set search_path = '' as $$
declare f jsonb; o jsonb; n numeric; un text; result jsonb:='[]';
begin
 for f in select value from jsonb_array_elements(snap->'ingredients') loop
  o:=ov->(f->>'ingredientId');un:=coalesce(o->>'unit',f->>'unit');
  n:=case when o is not null then private.qty(o->'quantity')
   when f->>'scalingRule'='to_taste' or un in ('适量','少许') then null
   when f->>'scalingRule'='fixed' then (f->>'quantity')::numeric
   else (private.clean((f->>'quantity')::float8*people*appetite::float8*portion::float8)::float8/(snap->>'baseServings')::float8)::text::numeric end;
  result:=result||jsonb_build_object('ingredientId',f->>'ingredientId','unit',un,'cooking',n,'purchase',private.purchase(n,un));
 end loop;return result;
end $$;
-- Compact scalar representation for existing JSON.stringify keys, not a JSONB object sort.
create function private.numstr(j jsonb) returns text language plpgsql immutable security invoker set search_path = '' as $$
declare n numeric:=(j#>>'{}')::numeric;
begin if n is null then return 'null'; end if;
 if n>=1e21 or (n>0 and n<1e-6) then return replace(n::float8::text,'e-0','e-');end if;return trim_scale(n)::text;end $$;
create function private.menu_signature(plan uuid) returns text language sql stable security invoker set search_path = '' as $$
 select '['||coalesce(string_agg('{"recipeId":'||(recipe_snapshot->'id')::text||',"seedVersion":'||(recipe_snapshot->'seedVersion')::text||',"amounts":['||
 (select string_agg('{"ingredientId":'||(f->'ingredientId')::text||',"unit":'||(f->'unit')::text||',"cooking":'||private.numstr(f->'cooking')||',"purchase":'||private.numstr(f->'purchase')||'}',',' order by ord) from jsonb_array_elements(amounts) with ordinality t(f,ord))||']}',',' order by position),'')||']' from public.meal_plan_items where meal_plan_id=plan $$;

-- Ordered JSON row model. Keep only marks whose source signature still matches.
create function private.saved(list uuid) returns jsonb language sql stable security invoker set search_path = '' as $$
 select coalesce(jsonb_agg(to_jsonb(s)-array['id','list_id','owner_id','position','created_at','updated_at','available_qty_snapshot'] order by position),'[]') from public.shopping_list_items s where list_id=list $$;
create function private.project(plan uuid, cleared boolean, prior jsonb) returns jsonb
language plpgsql stable security invoker set search_path = '' as $$
declare d public.meal_plan_items; a jsonb; f jsonb; src jsonb; rid text; ing text; un text; base text; factor int;
 k text; acc jsonb:='{}'; keys text[]:='{}'; g jsonb; known boolean; total float8; delta float8; prev float8;
 result jsonb:='[]'; qty numeric; sig text; mark jsonb; who uuid;
begin
 if not cleared then
 for d in select * from public.meal_plan_items where meal_plan_id=plan order by position loop
  rid:=d.recipe_snapshot->>'id';
  for f,a in select * from rows from(jsonb_array_elements(d.recipe_snapshot->'ingredients'),jsonb_array_elements(d.amounts)) as t(food,amt) loop
   ing:=f->>'ingredientId';un:=a->>'unit';known:=a->>'cooking' is not null and public.foodday_exact_unit(un);
   base:=case when not known then un when un in ('g','kg','克','千克','斤','两') then 'g'
    when un in ('ml','l','L','升','毫升','标准大勺','标准小勺','大勺','小勺') then 'ml' else un end;
   factor:=case when un in ('kg','千克','升','L','l') then 1000 when un='斤' then 500 when un='两' then 50 when un in ('大勺','标准大勺') then 15 when un in ('小勺','标准小勺') then 5 else 1 end;
   k:='['||to_json(ing)::text||','||to_json(base)::text||','||(not known)::text||']';g:=acc->k;
   if g is null then
    keys:=array_append(keys,k);who:=case when left(ing,7)='custom-' then auth.uid() end;
    g:=jsonb_build_object('item_key',k,'item_type','recipe','ingredient_id',coalesce(who::text||':','')||ing,'ingredient_owner_id',who,'name_snapshot',f->>'name','unit',base,
     'source_recipe_ids','[]'::jsonb,'source_snapshot','[]'::jsonb,'total',case when known then 0 end,'error',0);
   end if;
   if known then
    prev:=(g->>'total')::float8;delta:=(a->>'cooking')::float8*factor-(g->>'error')::float8;total:=prev+delta;
    g:=g||jsonb_build_object('total',total::text,'error',(total-prev-delta)::text);
   end if;
   src:=jsonb_build_object('recipeId',rid,'name',d.recipe_snapshot->>'name','standard',f->'quantity','standardUnit',f->>'unit','servings',d.recipe_snapshot->'baseServings','cooking',a->'cooking','unit',un,'manual',d.overrides ? ing,'seasoning',f->'isSeasoning');
   g:=g||jsonb_build_object('source_recipe_ids',(g->'source_recipe_ids')||to_jsonb(rid),'source_snapshot',(g->'source_snapshot')||src);
   acc:=jsonb_set(acc,array[k],g);
  end loop;
 end loop;
 end if;
 foreach k in array keys loop
  g:=acc->k;qty:=private.clean((g->>'total')::float8);
  select '['||string_agg('['||(s->'recipeId')::text||','||private.numstr(s->'cooking')||','||(s->'unit')::text||']',',' order by (s->>'recipeId') collate "C")||']' into sig from jsonb_array_elements(g->'source_snapshot') s;
  select x into mark from jsonb_array_elements(prior) x where x->>'item_key'=k and x->>'signature'=sig;
  perform private.require(mark is null or mark->'planned_qty'='null' or public.foodday_exact_unit(g->>'unit'),'shopping_mismatch');
  result:=result||((g-'total'-'error')||jsonb_build_object('signature',sig,'required_qty',qty,'suggested_qty',private.purchase(qty,g->>'unit'),'planned_qty',mark->'planned_qty','checked',coalesce(mark->'checked','false')));
 end loop;
 for g in select value from jsonb_array_elements(prior) where value->>'item_type'='extra' loop result:=result||g;end loop;
 return result;
end $$;

create function private.shop_change(r jsonb, lines jsonb) returns jsonb language plpgsql immutable security invoker set search_path = '' as $$
declare op text:=r->>'op'; item jsonb:=r->'item'; patch jsonb:=r->'patch'; idx int; x jsonb;
begin
 if op='clear' then return '[]';end if;
 if op='extra' then
  perform private.fields(item,'id name unit quantity');
  perform private.require(private.uid(item->'id') and private.str(item->'name') and item->>'name'=private.trimmed(item->>'name') and public.foodday_exact_unit(item->>'unit') and private.qty(item->'quantity')>0);
  perform private.require(not exists(select from jsonb_array_elements(lines) t where t->>'item_key'=item->>'id'),'duplicate');
  return lines||jsonb_build_object('item_key',item->>'id','item_type','extra','ingredient_id',null,'ingredient_owner_id',null,'name_snapshot',item->>'name','unit',item->>'unit','required_qty',null,'suggested_qty',item->'quantity','planned_qty',null,'checked',false,'source_recipe_ids','[]'::jsonb,'source_snapshot','[]'::jsonb,'signature',item->>'id');
 end if;
 if op in ('removeExtra','mark') then
  perform private.require(private.str(r->'itemKey'));
  select value,(ordinality-1)::int into x,idx from jsonb_array_elements(lines) with ordinality where value->>'item_key'=r->>'itemKey';
  perform private.require(found,'line_missing');
  if op='removeExtra' then perform private.require(x->>'item_type'='extra');return lines-idx;end if;
  perform private.fields(patch,'checked planned',true);
  if patch ? 'checked' then perform private.require(jsonb_typeof(patch->'checked')='boolean');x:=x||jsonb_build_object('checked',patch->'checked');end if;
  if patch ? 'planned' then
   if patch->'planned'<>'null' then perform private.qty(patch->'planned');perform private.require(public.foodday_exact_unit(x->>'unit')); end if;
   if patch->'planned'<>x->'planned_qty' then x:=x||'{"checked":false}'::jsonb;end if;
   x:=x||jsonb_build_object('planned_qty',patch->'planned');
  end if;
  return jsonb_set(lines,array[idx::text],x);
 end if;return lines;
end $$;
-- Lock one visible recipe before creating a new reference. Never fetch a new template for existing dishes.
create function private.ref(local_id text, only_private boolean) returns text language plpgsql security invoker set search_path = '' as $$
declare k text;
begin
 select r.id into k from public.recipes r where r.local_key=local_id and r.archived_at is null
 and r.scope='private' and r.owner_id=auth.uid() for update;
 -- Public catalog is read-only for this role. A locking read would require the private UPDATE policy.
 if not found and not only_private then
  select r.id into k from public.recipes r where r.local_key=local_id and r.scope='public' and r.owner_id is null and r.archived_at is null;
 end if;
 perform private.require(found,'foodday_recipe_not_found');return k;
end $$;
create function private.menu_tx(r jsonb) returns jsonb language plpgsql security invoker set search_path = '' as $$
declare u uuid:=auth.uid();plan uuid:=(r->>'id')::uuid;expected int:=(r->>'expected')::numeric;op text:=r->>'op';
 m public.meal_plans;l public.shopping_lists;d public.meal_plan_items;
 patch jsonb:=r->'patch'; v jsonb:=r->'value';key0 text:=r->>'ingredientId';rid text:=r->>'recipeId';
 snap jsonb;physical text;who uuid; n int;portion numeric:=1; amt jsonb;people int;factor numeric;pos int;
 lines jsonb;sig text;reset_people boolean:=false;reset_app boolean:=false;added timestamptz;
begin
 select * into m from public.meal_plans where id=plan and owner_id=u and status='draft' for update;
 perform private.require(found,'not_found');perform private.require(m.version=expected,'version_conflict');
 select * into l from public.shopping_lists where meal_plan_id=plan and owner_id=u and status='open' for update;
 perform private.require(found and l.version=expected and not l.inventory_deduct_enabled,'version_mismatch');
 perform private.require(l.cleared_signature is null or l.cleared_signature=private.menu_signature(plan),'stale_clear');
 lines:=private.saved(l.id);
 perform private.require(not exists(select from public.shopping_list_items where list_id=l.id and available_qty_snapshot is not null)
  and private.project(plan,l.cleared_signature is not null,lines)=lines,'shopping_mismatch');
 for d in select * from public.meal_plan_items where meal_plan_id=plan loop
  perform private.require(d.amounts=private.amounts(d.recipe_snapshot,coalesce(d.legacy_people,m.people),coalesce(d.legacy_appetite,m.appetite_factor),d.portion_factor,d.overrides),'shopping_mismatch');
 end loop;
 if op='delete' then
  delete from public.meal_plans where id=plan and owner_id=u and version=expected;perform private.require(found,'version_conflict');
  return jsonb_build_object('id',plan,'deleted',true);
 elsif op='settings' then
  perform private.fields(patch,'people appetiteFactor mealDate mealType name',true);
  perform private.require(r->>'choice' in ('keep','reset'));
  if patch ? 'name' then perform private.require(private.str(patch->'name'));m.name:=patch->>'name';end if;m.name:=private.trimmed(m.name);
  if patch ? 'mealDate' then m.meal_date:=private.day(patch->'mealDate');end if;
  if patch ? 'mealType' then perform private.require(patch->>'mealType' in ('lunch','breakfast','dinner','other'));m.meal_type:=patch->>'mealType';end if;
  if patch ? 'people' then
   people:=private.whole(patch->'people',1,99);
   reset_people:=people<>m.people or exists(select from public.meal_plan_items where meal_plan_id=plan and legacy_people is not null);m.people:=people;
  end if;
  if patch ? 'appetiteFactor' then
   factor:=private.qty(patch->'appetiteFactor');perform private.require(factor in (0.8,1,1.2));
   reset_app:=factor<>m.appetite_factor or exists(select from public.meal_plan_items where meal_plan_id=plan and legacy_appetite is not null);m.appetite_factor:=factor;
  end if;
 end if;
 update public.meal_plans set name=m.name,meal_date=m.meal_date,meal_type=m.meal_type,people=m.people,appetite_factor=m.appetite_factor,version=expected+1 where id=plan and version=expected and owner_id=u;
 perform private.require(found,'version_conflict');
 if op in ('add','legacy') then
  perform private.require(private.str(r->'recipeId') and private.str(r->'seedVersion') and private.str(r->'addedAt') and r->>'addedAt' ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}Z$');
  added:=(r->>'addedAt')::timestamptz;perform private.require(to_char(added at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')=r->>'addedAt');
  physical:=private.ref(rid,false);who:=case when physical<>rid then u end;
  snap:=public.fd_recipe(physical,who);perform private.require(snap->>'seedVersion'=r->>'seedVersion','template_conflict');
  perform private.require(not exists(select from public.meal_plan_items where meal_plan_id=plan and recipe_id=physical),'duplicate');
  people:=m.people;factor:=m.appetite_factor;
  if op='legacy' then
   people:=private.whole(r->'people',1,99);factor:=private.qty(r->'appetite');portion:=private.qty(r->'portion');
   perform private.require(who is null and factor in (0.8,1,1.2) and portion in (0.75,1,1.25),'legacy_review_required');
  end if;
  amt:=private.amounts(snap,people,factor,portion,'{}');
  perform private.require(op<>'legacy' or amt=r->'amounts','legacy_review_required');
  select coalesce(max(position),-1)+1 into pos from public.meal_plan_items where meal_plan_id=plan;
  insert into public.meal_plan_items(meal_plan_id,recipe_id,recipe_owner_id,added_at,position,portion_factor,overrides,amounts,legacy_people,legacy_appetite)
    values(plan,physical,who,added,pos,portion,'{}',amt,nullif(people,m.people),nullif(factor,m.appetite_factor)) returning * into d;
  perform private.require(d.recipe_snapshot=snap and d.amounts=amt,'snapshot_mismatch');
 elsif op='remove' then
  perform private.require(jsonb_typeof(r->'ids')='array');perform private.require(jsonb_array_length(r->'ids')>0 and not exists(select from jsonb_array_elements(r->'ids') j where private.str(j) is not true));
  delete from public.meal_plan_items where meal_plan_id=plan and (recipe_snapshot->>'id') in (select jsonb_array_elements_text(r->'ids'));
  get diagnostics n=row_count;perform private.require(n=jsonb_array_length(r->'ids'),'selection_changed');
 elsif op in ('portion','override','settings') then
  if op<>'settings' then perform private.require(private.str(r->'recipeId'));end if;
  n:=0;
  for d in select * from public.meal_plan_items where meal_plan_id=plan and (op='settings' or recipe_snapshot->>'id'=rid) loop
   n:=n+1;
   if op='portion' then d.portion_factor:=private.qty(v);perform private.require(d.portion_factor in (0.75,1,1.25),'份量无效');
   elsif op='override' then
    perform private.require(private.str(r->'ingredientId') and exists(select from jsonb_array_elements(d.recipe_snapshot->'ingredients') f where f->>'ingredientId'=key0),'invalid_override');
    if v='null' then d.overrides:=d.overrides-key0;
    else perform private.fields(v,'quantity unit');perform private.qty(v->'quantity');perform private.require(public.foodday_exact_unit(v->>'unit'),'invalid_override');d.overrides:=jsonb_set(d.overrides,array[key0],v);end if;
   else
    if reset_people then d.legacy_people:=null;if r->>'choice'='reset' then d.overrides:='{}';end if;end if;
    if reset_app then d.legacy_appetite:=null;end if;
   end if;
   amt:=private.amounts(d.recipe_snapshot,coalesce(d.legacy_people,m.people),coalesce(d.legacy_appetite,m.appetite_factor),d.portion_factor,d.overrides);
   update public.meal_plan_items set portion_factor=d.portion_factor,overrides=d.overrides,legacy_people=d.legacy_people,legacy_appetite=d.legacy_appetite,amounts=amt where id=d.id and meal_plan_id=plan;
   perform private.require(found,'version_conflict');
  end loop;
  perform private.require(op='settings' or n=1,'not_found');
 end if;
 sig:=private.menu_signature(plan);
 if op<>'clear' and sig is distinct from l.cleared_signature then sig:=null;end if;
 lines:=private.shop_change(r,lines);lines:=private.project(plan,sig is not null,lines);
 update public.shopping_lists set version=expected+1,cleared_signature=sig where id=l.id and version=expected and owner_id=u;
 perform private.require(found,'version_conflict');
 delete from public.shopping_list_items where list_id=l.id;
 insert into public.shopping_list_items(list_id,position,item_key,item_type,ingredient_id,ingredient_owner_id,name_snapshot,unit,required_qty,suggested_qty,planned_qty,checked,source_recipe_ids,source_snapshot,signature)
 select l.id,t.ordinality-1,x.item_key,x.item_type,x.ingredient_id,x.ingredient_owner_id,x.name_snapshot,x.unit,x.required_qty,x.suggested_qty,x.planned_qty,x.checked,x.source_recipe_ids,x.source_snapshot,x.signature
 from jsonb_array_elements(lines) with ordinality t cross join lateral jsonb_populate_record(null::public.shopping_list_items,t.value) x;
 perform private.require(private.saved(l.id)=lines and exists(select from public.meal_plans where id=plan and version=expected+1 and name=m.name and meal_date=m.meal_date and meal_type=m.meal_type and meal_plans.people=m.people and appetite_factor=m.appetite_factor) and exists(select from public.shopping_lists where id=l.id and version=expected+1 and cleared_signature is not distinct from sig),'readback_loss');
 return jsonb_build_object('id',plan,'version',expected+1);
end $$;
-- Only this dispatcher runs as fd_sync. The public owner receives no business table grants.
create function private.fd_api_write(p_request jsonb) returns jsonb
language plpgsql security definer set search_path = '' set extra_float_digits = 1 as $$
declare u uuid:=auth.uid();r jsonb:=p_request; op text:=r->>'op'; d jsonb:=r->'draft'; ticket record; result jsonb; expected int; fields text;
begin
 perform private.require(u is not null,'foodday_auth_required');
 perform private.require(jsonb_typeof(r)='object' and private.str(r->'op') and private.str(r->'key'));
 fields:=case op
  when 'create' then 'draft' when 'recipe' then 'recipe expected' when 'archive' then 'id expected' when 'favorite' then 'id enabled'
  when 'add' then 'id expected recipeId seedVersion addedAt' when 'legacy' then 'id expected recipeId seedVersion addedAt people appetite portion amounts'
  when 'remove' then 'id expected ids' when 'portion' then 'id expected recipeId value' when 'override' then 'id expected recipeId ingredientId value'
  when 'settings' then 'id expected patch choice' when 'mark' then 'id expected itemKey patch' when 'extra' then 'id expected item'
  when 'removeExtra' then 'id expected itemKey' when 'clear' then 'id expected' when 'delete' then 'id expected' end;
 perform private.require(fields is not null,'foodday_unknown_operation');perform private.fields(r,'key op '||fields);
 if r ? 'expected' then expected:=private.whole(r->'expected',case when op='recipe' then 0 else 1 end,2147483647);end if;
 if op in ('favorite','archive') then perform private.require(private.str(r->'id'));
 elsif op not in ('create','recipe') then perform private.require(private.uid(r->'id')); end if;
 select * into strict ticket from public.foodday_begin_request(r);
 perform private.require(ticket.owner_id=u,'owner');
 if ticket.replayed then
  perform private.require(ticket.status='succeeded' and ticket.result_reference is not null,'in_progress');
  return ticket.result_reference::jsonb;
 end if;
 case op
  when 'create' then
   perform private.fields(d,'id ownerId clientUuid mealDate mealType people appetiteFactor status name version items');
   perform private.require(d->>'ownerId'=u::text,'owner');
   perform private.require(private.uid(d->'id') and private.uid(d->'clientUuid') and private.str(d->'name') and d->>'status'='draft' and d->'version'='1' and d->'items'='[]' and d->>'mealType' in ('breakfast','lunch','dinner','other'));
   result:=public.foodday_create_draft((d->>'id')::uuid,d->>'name',(d->>'clientUuid')::uuid,private.day(d->'mealDate'),d->>'mealType',private.whole(d->'people',1,99)::int,private.qty(d->'appetiteFactor'));
  when 'recipe' then result:=private.put_recipe(r->'recipe',expected);
  when 'favorite' then
   perform private.require(jsonb_typeof(r->'enabled')='boolean');perform private.ref(r->>'id',false);
   result:=public.foodday_set_favorite(r->>'id',(r->>'enabled')::boolean);
  when 'archive' then
   perform private.ref(r->>'id',true);result:=public.foodday_archive_private_recipe(r->>'id',expected);
  else result:=private.menu_tx(r);
 end case;
 perform public.foodday_finish_operation('sync.v2',ticket.idempotency_key,ticket.payload_hash,'succeeded',result::text);
 return result;
end $$;
alter function private.require(boolean,text) owner to fd_sync;
alter function private.fields(jsonb,text,boolean) owner to fd_sync;
alter function private.trimmed(text) owner to fd_sync;
alter function private.str(jsonb) owner to fd_sync;
alter function private.uid(jsonb) owner to fd_sync;
alter function private.qty(jsonb) owner to fd_sync;
alter function private.whole(jsonb,bigint,bigint) owner to fd_sync;
alter function private.day(jsonb) owner to fd_sync;
alter function private.put_recipe(jsonb,integer) owner to fd_sync;
alter function private.clean(float8) owner to fd_sync;
alter function private.purchase(numeric,text) owner to fd_sync;
alter function private.amounts(jsonb,integer,numeric,numeric,jsonb) owner to fd_sync;
alter function private.numstr(jsonb) owner to fd_sync;
alter function private.menu_signature(uuid) owner to fd_sync;
alter function private.saved(uuid) owner to fd_sync;
alter function private.project(uuid,boolean,jsonb) owner to fd_sync;
alter function private.shop_change(jsonb,jsonb) owner to fd_sync;
alter function private.ref(text,boolean) owner to fd_sync;
alter function private.menu_tx(jsonb) owner to fd_sync;
alter function private.fd_api_write(jsonb) owner to fd_sync;
revoke all on all functions in schema private from public,anon,authenticated,fd_api_owner;
grant execute on function private.fd_api_write(jsonb) to fd_api_owner;
create function public.api_write(p_request jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
 if auth.uid() is null then raise exception 'foodday_auth_required';end if;
 return private.fd_api_write(p_request);
exception when unique_violation then raise exception 'duplicate';
 when data_exception or integrity_constraint_violation then raise exception 'shape';
end $$;
alter function public.api_write(jsonb) owner to fd_api_owner;
revoke all on function public.api_write(jsonb) from public,anon,authenticated;
grant execute on function public.api_write(jsonb) to authenticated;
commit;





