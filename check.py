"""CI-only, synthetic PostgreSQL 17 contract checks. No host connection options."""
import hashlib
import json
import os
from pathlib import Path
import re
import select
import subprocess
import sys
import time
import uuid

ROOT = Path(__file__).resolve().parent
A, B = (str(uuid.UUID(int=i)) for i in (1, 2))
TABLES = ('ingredients ingredient_aliases recipes recipe_ingredients recipe_tags '
          'favorites meal_plans meal_plan_items shopping_lists shopping_list_items '
          'operation_requests user_settings').split()
OPS = set('create recipe favorite archive add legacy remove override portion settings mark extra removeExtra clear delete'.split())
seen = set()
clients = []
phase = 'preflight'
start = time.monotonic()


def check(ok, reason):
    if not ok:
        raise RuntimeError(reason)


def log(label, **fields):
    print(json.dumps(dict(event=label, ms=round((time.monotonic()-start)*1000), **fields)), flush=True)


def uid():
    return str(uuid.uuid4())


def quote(value):
    return "'" + value.replace("'", "''") + "'"


def payload(req):
    return quote(json.dumps(req, ensure_ascii=False, allow_nan=False)) + '::jsonb'


def command(user):
    return ['docker', 'exec', '-i', '--user', user, cid, '/usr/bin/stdbuf', '-oL', '/usr/lib/postgresql/17/bin/psql', '-XqAtw', '-h', '/tmp',
            '-U', user, '-d', 'postgres', '-v', 'VERBOSITY=terse']


def setup(sql):
    r = subprocess.run(command('postgres') + ['-v', 'ON_ERROR_STOP=1'], input=sql,
                       stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=30)
    check(r.returncode == 0, 'fixture-load')


class Session:
    # One docker exec and one psql process for the whole session. A marker follows
    # each statement. Never send the commit until its preceding result is checked.
    def __init__(self, user):
        self.p = subprocess.Popen(command(user), stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.DEVNULL, bufsize=0)
        clients.append(self.p)
        self.buf = b''
        self.busy = False
        self.sql("set statement_timeout='20s'")
        self.sql("set lock_timeout='12s'")
        self.sql("set idle_in_transaction_session_timeout='35s'")
        self.sql("set timezone='UTC'")
        self.pid = int(self.sql('select pg_backend_pid()'))
        self.base = self.identity()

    def send(self, sql):
        check(not self.busy, 'out-of-order')
        self.busy = True
        self.marker = 'END_' + uuid.uuid4().hex
        text = sql.strip() + ';\n\\if :ERROR\n\\echo ' + self.marker + ' :SQLSTATE :LAST_ERROR_MESSAGE\n'
        text += '\\else\n\\echo ' + self.marker + ' :SQLSTATE\n\\endif\n'
        self.p.stdin.write(text.encode())
        self.p.stdin.flush()

    def receive(self, error=None):
        deadline = time.monotonic()+24
        lines = []
        while True:
            if b'\n' not in self.buf:
                left = deadline-time.monotonic()
                check(left > 0 and select.select([self.p.stdout], [], [], left)[0], 'psql-timeout')
                data = os.read(self.p.stdout.fileno(), 65536)
                check(data, 'psql-eof')
                self.buf += data
                continue
            row, self.buf = self.buf.split(b'\n', 1)
            row = row.decode()
            if row.startswith(self.marker+' '):
                self.busy = False
                status = row[len(self.marker)+1:]
                if error is None:
                    check(status == '00000', 'unexpected-sql-' + status[:5])
                else:
                    ok = status.startswith('42501 ') if error=='42501' else status=='P0001 '+error
                    check(ok and not lines, 'wrong-error-' + status[:5])
                return '\n'.join(lines)
            lines.append(row)

    def sql(self, sql):
        self.send(sql)
        return self.receive()

    def value(self, expr):
        return json.loads(self.sql('select to_jsonb(('+expr+'))'))

    def identity(self):
        return self.value("jsonb_build_array(pg_backend_pid(),session_user,current_user,current_setting('search_path'),nullif(current_setting('request.jwt.claim.sub',true),''),current_database())")

    def reset_check(self):
        check(self.identity() == self.base and self.base[1:3] == ['nobody','nobody'] and
              self.base[4:] == [None,'postgres'], 'identity-leak')
        check(obs.sql(f"select count(*) from pg_stat_activity where pid={self.pid} and state='idle' and xact_start is null") == '1', 'not-idle')

    def begin(self, who):
        self.reset_check()
        self.sql('begin isolation level read committed')
        self.sql('set local role authenticated')
        self.sql("set local search_path to public, pg_catalog" )
        self.sql('set local request.jwt.claim.sub='+quote(who))
        check(self.identity()[2:5] == ['authenticated','public, pg_catalog',who or None], 'context')
        check(self.value('jsonb_build_array(auth.uid())') == [who or None], 'uid')

    def end(self, commit):
        self.sql('commit' if commit else 'rollback')
        self.reset_check()


BOOT = f"""
create role anon nologin;
create role authenticated nologin;
create role nobody login noinherit nosuperuser nocreatedb nocreaterole nobypassrls;
grant authenticated to nobody with inherit false, set true;
create schema auth;
create table auth.users(id uuid primary key);
insert into auth.users values ('{A}'),('{B}');
create function auth.uid() returns uuid language sql stable as
$$select nullif(current_setting('request.jwt.claim.sub',true),'')::uuid$$;
grant usage on schema auth to authenticated;
"""
SEED = """
insert into ingredients(id,local_key,scope,owner_id,canonical_name,category,base_unit)
values ('grain','grain','public',null,'Grain','fixture','g');
insert into recipes(id,local_key,scope,owner_id,seed_group,name,category,base_servings,minutes,difficulty,steps,seed_version)
values ('sample','sample','public',null,'主食','Sample','主食',2,5,'easy','["Mix"]','fixture-v1');
insert into recipe_ingredients(recipe_id,recipe_owner_id,ingredient_id,ingredient_owner_id,display_name,quantity,unit,scaling_rule,is_seasoning,display_order)
values ('sample',null,'grain',null,'Grain',100,'g','linear',false,0);
create function public.fixture_abort() returns trigger language plpgsql set search_path='' as $$
begin
 if current_setting('fixture.point',true)=tg_argv[0] then raise exception 'fixture_abort_%',tg_argv[0]; end if;
 return new;
end $$;
revoke all on function public.fixture_abort() from public;
create trigger fixture_line after insert on shopping_list_items for each row execute function public.fixture_abort('line');
create trigger fixture_end after update on operation_requests for each row when (new.status='succeeded') execute function public.fixture_abort('receipt');
"""


def inventory():
    check(obs.sql('show server_version_num') == '170012', 'server-version')
    check(obs.sql('show listen_addresses') == '' and obs.sql('show server_encoding') == 'UTF8', 'environment')
    check(len({a.pid,b.pid,obs.pid}) == 3, 'backend-ids')
    check(obs.sql("select count(*) from pg_roles where rolname in ('fd_api_owner','fd_sync','fd_request_writer','fd_draft_writer') and not (rolsuper or rolcanlogin or rolbypassrls or pg_has_role('authenticated',oid,'member'))") == '4', 'roles')
    for name in TABLES:
        ok = obs.value(f"select relrowsecurity and relforcerowsecurity from pg_class where oid='public.{name}'::regclass")
        check(ok, 'rls')
        if name != 'user_settings':
            check(obs.value(f"not has_any_column_privilege('authenticated','public.{name}','INSERT,UPDATE,REFERENCES') and not has_table_privilege('authenticated','public.{name}','DELETE,TRUNCATE')"), 'direct-write')
    check(obs.value("""has_function_privilege('authenticated','public.api_write(jsonb)','execute')
      and not has_function_privilege('anon','public.api_write(jsonb)','execute')
      and not has_schema_privilege('authenticated','private','usage')
      and not has_any_column_privilege('authenticated','operation_requests','select')
      and not pg_has_role('fd_api_owner','fd_sync','member')
      and not exists(select from pg_proc where pronamespace='private'::regnamespace and
            (has_function_privilege('authenticated',oid,'execute') or has_function_privilege('anon',oid,'execute')))
      and (select count(*)=2 and bool_and(prosecdef and 'search_path=""'=any(proconfig)
          and pg_get_userbyid(proowner)=case when proname='api_write' then 'fd_api_owner' else 'fd_sync' end)
          from pg_proc where oid in ('public.api_write(jsonb)'::regprocedure,'private.fd_api_write(jsonb)'::regprocedure))"""), 'acl')
    for sql in ("select private.fd_api_write('{}'::jsonb)","select * from public.foodday_begin_request('{}'::jsonb)",
                'select * from operation_requests',"update meal_plans set name='x' where false"):
        a.begin(A)
        a.send(sql)
        a.receive('42501')
        a.end(False)
    log('acl',denied=4,tables=len(TABLES),client='nobody',effective='authenticated')
    log('native', server=obs.sql('show server_version'), encoding=obs.sql('show server_encoding'),
        collation=obs.sql('select datcollate from pg_catalog.pg_database where datname=current_database()'), zone=obs.sql('show timezone'), isolation='read committed',
        pidA=a.pid,pidB=b.pid,observer=obs.pid,role='authenticated',pool='NOT RUN',realAuth='NOT RUN')


def snapshot():
    expr = ','.join(f"(select coalesce(jsonb_agg(to_jsonb(t) order by to_jsonb(t)::text),'[]') from public.{name} t)" for name in TABLES)
    return obs.sql('select jsonb_build_array('+expr+')')


def digest(s):
    return hashlib.sha256(s.encode()).hexdigest()


def req(op, **kw):
    return dict(key=uid(),op=op,**kw)


def rpc(q):
    return 'select public.api_write('+payload(q)+')'


def receipt(q, result, who=A):
    match = obs.value(f"""select count(*)=1 from operation_requests where owner_id='{who}' and
       operation_type='sync.v2' and idempotency_key={quote(q['key'])} and status='succeeded'
       and payload_hash=encode(sha256(convert_to({payload(q)}::text,'UTF8')),'hex')
       and result_reference::jsonb={payload(result)}""")
    check(match, 'receipt')
    seen.add(q['op'])


def call(q, who=A, error=None, point=None, session=None):
    s = session or a
    before = snapshot() if error else None
    s.begin(who)
    if point:
        s.sql('set local fixture.point='+quote(point))
    s.send(rpc(q))
    out = s.receive(error)
    s.end(error is None)
    if error:
        after = snapshot()
        check(before == after, 'unexpected-mutation')
        log('denied', op=q['op'], error=error, before=digest(before), after=digest(after))
        return
    result = json.loads(out)
    receipt(q,result,who)
    log('committed',op=q['op'],key=q['key'],result=result)
    return result


def race(label, first, second, error=None, undo=False):
    # A holds its RPC changes open. B cannot finish until A releases its lock.
    before = snapshot()
    a.begin(A)
    log('begin-A',scenario=label,pid=a.pid,op=first['op'])
    one = json.loads(a.sql(rpc(first)))
    b.begin(A)
    log('begin-B',scenario=label,pid=b.pid,op=second['op'])
    b.send(rpc(second))
    deadline = time.monotonic()+6
    while time.monotonic() < deadline:
        proof = obs.value(f"""select coalesce(jsonb_agg(jsonb_build_array(x.pid,y.pid,x.xact_start,y.xact_start,
           y.query_start,clock_timestamp(),y.wait_event_type,y.wait_event,pg_blocking_pids(y.pid))),'[]')
           from pg_stat_activity x cross join pg_stat_activity y where x.pid={a.pid} and y.pid={b.pid}
           and x.datname=y.datname and x.datname=current_database() and x.xact_start is not null
           and y.xact_start is not null and x.state='idle in transaction' and y.state='active'
           and y.wait_event_type='Lock' and x.pid=any(pg_blocking_pids(y.pid))""")
        if proof:
            break
        time.sleep(.04)
    check(len(proof)==1 and snapshot()==before, 'overlap-or-dirty-read')
    hashes=[obs.sql(f"select encode(sha256(convert_to({payload(q)}::text,'UTF8')),'hex')") for q in (first,second)]
    log('blocked', scenario=label, proof=proof, hashes=hashes, keys=[first['key'],second['key']], before=digest(before))
    a.end(not undo)
    log('release-A', scenario=label, rollback=undo)
    out = b.receive(error)
    b.end(error is None)
    two = None if error else json.loads(out)
    if not undo:
        receipt(first,one)
    if not error:
        receipt(second,two)
    after = snapshot()
    check(len(json.loads(after)[10])-len(json.loads(before)[10]) == (2 if not error and first['key']!=second['key'] and not undo else 1), 'ticket-count')
    log('finished-B', scenario=label, error=error, resultA=None if undo else one, resultB=two, after=digest(after))
    return one,two


def template():
    return dict(id='private-'+uid(),ownerId=A,scope='private',name='Trial',category='主食',seedGroup='主食',
                description='',legacyId=0,seedVersion=uid(),sourceRecipeId=None,archivedAt=None,
                tags=[],baseServings=2,minutes=5,difficulty='easy',steps=['Mix'],
                ingredients=[dict(ingredientId='grain',name='Grain',aliases=[],quantity=100,unit='g',
                                  scalingRule='linear',isSeasoning=False,note=None,displayOrder=0)],
                cover=dict(status='pending',path=None,license='pending',attribution=None),
                nutrition=dict(status='missing',source=None,note='暂无可靠营养数据',
                               perServing=dict(kcal=None,proteinG=None,carbohydrateG=None,fatG=None)))


def make_recipe():
    r = template()
    check(call(req('recipe',recipe=r,expected=0)) == dict(id=r['id'],version=1), 'recipe')
    return r


def draft():
    return req('create',draft=dict(id=uid(),clientUuid=uid(),ownerId=A,name='Test',mealDate='2026-01-01',
                mealType='lunch',people=2,appetiteFactor=1,status='draft',version=1,items=[]))


def add(plan,r):
    return req('add',id=plan,expected=1,recipeId=r['id'],seedVersion=r['seedVersion'],addedAt='2026-01-01T00:00:00.000Z')


def favorite(r):
    return req('favorite',id=r['id'],enabled=True)


def archive(r,v=1):
    return req('archive',id=r['id'],expected=v)


def versions(plan,v):
    check(obs.value(f"select count(*)=1 from meal_plans m join shopping_lists l on l.meal_plan_id=m.id where m.id='{plan}' and m.version={v} and l.version={v} and m.owner_id=l.owner_id and m.owner_id='{A}'"), 'version-pair')


def lines(plan):
    return obs.value(f"select coalesce(jsonb_agg(to_jsonb(t) order by position),'[]') from shopping_list_items t join shopping_lists l on t.list_id=l.id where l.meal_plan_id='{plan}'")


def amount(plan,n):
    rows = [x for x in lines(plan) if x['item_type']=='recipe']
    check(len(rows)==1 and rows[0]['required_qty']==n and rows[0]['suggested_qty']==n and
          rows[0]['ingredient_id']=='grain' and rows[0]['unit']=='g', 'quantity')
    return rows[0]


def trace(plan,r):
    data = obs.value(f"select jsonb_build_array(id,recipe_id,recipe_snapshot) from meal_plan_items where meal_plan_id='{plan}' and recipe_id='{A}:{r['id']}'")
    check(data[1:]==[A+':'+r['id'],r], 'snapshot')
    log('snapshot',item=data[0],hash=digest(json.dumps(data,sort_keys=True)))
    return data


def archived(r,v):
    ref = A+':'+r['id']
    check(obs.value(f"select version={v} and archived_at is not null from recipes where id='{ref}'"), 'archive')
    check(obs.sql(f"select count(*) from favorites where recipe_id='{ref}'")=='0', 'archive-link')
    check(obs.sql(f"select count(*) from favorites where owner_id='{B}' and recipe_id='sample'")=='1', 'foreign-link')


def isolation(plan,r):
    # No lock required: both synthetic accounts are active in different backends.
    a.begin(A)
    b.begin(B)
    check(obs.sql(f"select count(*) from pg_stat_activity where pid in ({a.pid},{b.pid}) and xact_start is not null and state='idle in transaction'")=='2','parallel-accounts')
    for table in ['meal_plans','meal_plan_items','shopping_lists','shopping_list_items','favorites','recipes','user_settings']:
        count = f"select count(*) from {table} where owner_id='{A}'"
        check(int(a.sql(count))>0 and b.sql(count)=='0','isolation-'+table)
    # Same key, same public object, two owners. B commits before A is released.
    first=req('favorite',id='sample',enabled=True)
    second=dict(first,enabled=False)
    left=json.loads(a.sql(rpc(first)))
    right=json.loads(b.sql(rpc(second)))
    check(left==dict(id='sample',enabled=True) and right==dict(id='sample',enabled=False),'account-writes')
    check(obs.sql(f"select count(*) from pg_stat_activity where pid in ({a.pid},{b.pid}) and xact_start is not null")=='2','account-overlap')
    b.end(True)
    receipt(second,right,B)
    check(obs.sql(f"select count(*) from operation_requests where idempotency_key='{first['key']}'")=='1','account-visibility')
    a.end(True)
    receipt(first,left,A)
    check(obs.sql(f"select owner_id from favorites where recipe_id='sample'")==A,'owner-split')
    log('parallel-accounts',pidA=a.pid,pidB=b.pid,key=first['key'],receipts=2)
    call(req('favorite',id='sample',enabled=True),B,session=b)
    call(req('favorite',id='sample',enabled=False))
    call(req('clear',id=plan,expected=2),B,'not_found',session=b)
    call(favorite(r),B,'foodday_recipe_not_found',session=b)
    call(archive(r),B,'foodday_recipe_not_found',session=b)
    call(draft(),B,'owner',session=b)
    call(favorite(r),'','foodday_auth_required')
    call(req('archive',id=[r['id']],expected=1),A,'shape')
    call(req('favorite',id=[r['id']],enabled=True),A,'shape')
    # The same physical connection changes identity after commit, explicit rollback and errors.
    for mode in ('commit','rollback','error'):
        if mode=='error':
            call(req('clear',id=plan,expected=999),A,'version_conflict')
        else:
            a.begin(A)
            check(a.sql(f"select count(*) from meal_plans where id='{plan}'")=='1','owner-visible')
            a.end(mode=='commit')
        a.begin(B)
        check(a.sql(f"select count(*) from meal_plans where id='{plan}'")=='0','borrowed-plan')
        check(a.sql("select count(*) from favorites where recipe_id='sample'")=='1','borrower-visible')
        a.end(True)
        log('reuse-simulation', pid=a.pid, previous=mode, roleReset=True, pathReset=True, uidReset=True, idle=True)


def business():
    global phase
    phase='business'
    a.begin(A)
    a.sql('insert into user_settings(default_people) values (2)')
    a.end(True)
    r=make_recipe()
    plan=call(draft())['id']
    versions(plan,1)
    fav=favorite(r)
    check(call(fav)==dict(id=r['id'],enabled=True),'fav-on')
    check(obs.sql(f"select count(*) from favorites where owner_id='{A}' and recipe_id='{A}:{r['id']}'")=='1','fav-row')
    check(call(req('favorite',id=r['id'],enabled=False))==dict(id=r['id'],enabled=False),'fav-off')
    check(obs.sql('select count(*) from favorites')=='0','fav-removed')
    fav=favorite(r)
    call(fav)
    call(dict(fav,id='sample'),B,session=b)
    check(obs.sql('select count(*) from favorites')=='2','owner-keys')
    q=add(plan,r)
    call(q,A,'fixture_abort_line','line')
    check(call(q)==dict(id=plan,version=2),'add')
    versions(plan,2)
    original=trace(plan,r)
    amount(plan,100)
    phase='isolation'
    isolation(plan,r)
    phase='snapshot-rollback'
    edited=dict(r,name='Edited',seedVersion=uid())
    check(call(req('recipe',recipe=edited,expected=1))==dict(id=r['id'],version=2),'edited')
    check(trace(plan,r)==original,'edit-history')
    ar=archive(r,2)
    call(ar,A,'fixture_abort_receipt','receipt')
    check(call(ar)==dict(id=r['id'],version=3),'archive-retry')
    archived(r,3)
    check(trace(plan,r)==original,'archive-history')
    before=snapshot()
    check(call(fav)==dict(id=r['id'],enabled=True) and snapshot()==before,'replay-old-favorite')
    phase='shopping'
    v=2
    def change(op,**fields):
        nonlocal v
        out=call(req(op,id=plan,expected=v,**fields))
        v+=1
        check(out==dict(id=plan,version=v),'result-'+op)
        versions(plan,v)
    change('portion',recipeId=r['id'],value=1.25)
    amount(plan,125)
    check(trace(plan,r)==original,'portion-history')
    change('override',recipeId=r['id'],ingredientId='grain',value=dict(quantity=80,unit='g'))
    amount(plan,80)
    change('settings',patch=dict(people=3),choice='keep')
    item=amount(plan,80)['item_key']
    change('mark',itemKey=item,patch=dict(checked=True))
    check(amount(plan,80)['checked'],'mark')
    change('mark',itemKey=item,patch=dict(planned=0))
    row=amount(plan,80)
    check(not row['checked'] and row['planned_qty']==0,'zero-plan')
    extra=dict(id=uid(),name='Extra',unit='g',quantity=3)
    change('extra',item=extra)
    check(len(lines(plan))==2 and any(x['item_key']==extra['id'] and x['suggested_qty']==3 for x in lines(plan)),'extra')
    change('removeExtra',itemKey=extra['id'])
    check(len(lines(plan))==1,'extra-removed')
    change('legacy',recipeId='sample',seedVersion='fixture-v1',addedAt='2026-01-01T00:00:01.000Z',people=2,appetite=1,portion=1,
           amounts=[dict(ingredientId='grain',unit='g',cooking=100,purchase=100)])
    amount(plan,180)
    check(obs.sql(f"select legacy_people from meal_plan_items where meal_plan_id='{plan}' and recipe_id='sample'")=='2','legacy')
    change('remove',ids=['sample'])
    amount(plan,80)
    call(req('clear',id=plan,expected=v),A,'fixture_abort_receipt','receipt')
    change('clear')
    check(not lines(plan) and obs.sql(f"select cleared_signature is not null from shopping_lists where meal_plan_id='{plan}'")=='t','clear')
    check(call(req('delete',id=plan,expected=v))==dict(id=plan,deleted=True),'delete')
    for t in ('meal_plans','meal_plan_items','shopping_lists','shopping_list_items'):
        check(obs.sql(f'select count(*) from {t}')=='0','cascade-'+t)
    check(seen==OPS,'operation-coverage')
    log('op-coverage', operations=sorted(seen))


def competition():
    global phase
    phase='idempotency'
    for mode in ('identical','different','rollback-first'):
        q=draft()
        other=dict(q,draft=dict(q['draft'],name='Second')) if mode=='different' else q
        x,y=race(mode,q,other,'foodday_idempotency_conflict' if mode=='different' else None,mode=='rollback-first')
        if mode=='identical':
            check(x==y,'same-receipt')
        result=y if mode=='rollback-first' else x
        plan=result['id']
        check(obs.sql(f"select id from meal_plans where local_id='{q['draft']['id']}' and name='Test'")==plan,'single-draft')
        versions(plan,1)
    phase='version-and-response-loss'
    for left,right in [('First','Second'),('Second','First')]:
        plan=call(draft())['id']
        def rename(name,v):
            return req('settings',id=plan,expected=v,patch=dict(name=name),choice='keep')
        first=rename(left,1)
        x,_=race('version-'+left,first,rename(right,1),'version_conflict')
        check(x==dict(id=plan,version=2) and obs.sql(f"select name from meal_plans where id='{plan}'")==left,'winner')
        versions(plan,2)
        # Client disregards the first response. Independently advance the object before retransmission.
        call(rename('Later',2))
        before=snapshot()
        check(call(first)==x and snapshot()==before,'lost-response')
        versions(plan,3)
    for operation in ('favorite','add'):
        for archive_first in (False,True):
            phase=operation+('-after-archive' if archive_first else '-before-archive')
            r=make_recipe()
            plan=call(draft())['id']
            use=favorite(r) if operation=='favorite' else add(plan,r)
            ar=archive(r)
            if archive_first:
                x,y=race(phase,ar,use,'foodday_recipe_not_found')
                check(x==dict(id=r['id'],version=2) and y is None,'archive-first')
            else:
                x,y=race(phase,use,ar)
                want=dict(id=r['id'],enabled=True) if operation=='favorite' else dict(id=plan,version=2)
                check(x==want and y==dict(id=r['id'],version=2),'use-first')
            archived(r,2)
            if operation=='add' and not archive_first:
                versions(plan,2)
                trace(plan,r)
                amount(plan,100)
            else:
                versions(plan,1)
                check(not lines(plan) and obs.sql(f"select count(*) from meal_plan_items where meal_plan_id='{plan}'")=='0','no-hanging-item')


def main():
    global cid,a,b,obs,phase
    check(sys.platform=='linux' and sys.version_info[:3]==(3,12,3) and not sys.flags.optimize,'runtime')
    expected=os.getenv('APPROVED_HEAD','')
    check(os.getenv('GITHUB_ACTIONS')=='true' and os.getenv('GITHUB_EVENT_NAME')=='workflow_dispatch' and
          os.getenv('GITHUB_REPOSITORY')=='foodday-preview-xun533772/foodday-pg17-validation' and
          re.fullmatch('[1-9][0-9]*',os.getenv('PIN_REPO','')) and
          os.getenv('GITHUB_REPOSITORY_ID')==os.getenv('PIN_REPO') and
          os.getenv('GITHUB_REF')=='refs/heads/main' and os.getenv('GITHUB_RUN_NUMBER')=='2' and
          os.getenv('GITHUB_RUN_ATTEMPT')=='1' and re.fullmatch('[0-9a-f]{40}',expected) and
          os.getenv('GITHUB_SHA')==expected==os.getenv('WORKFLOW_HEAD')==os.getenv('DISPATCH_HEAD'),'scope')
    cid=sys.argv[1]
    check(re.fullmatch('[0-9a-f]{64}',cid),'container')
    phase='load'
    setup(BOOT.encode())
    for f in ['001_user_settings.sql','002_db_d_r3_i_candidate.sql','003_trusted_transaction_layer.sql','004_public_trusted_rpc.sql']:
        phase=f[:3]
        setup((ROOT/f).read_bytes())
    phase='seed'
    setup(SEED.encode())
    phase='inventory'
    obs=Session('postgres')
    a,b=Session('nobody'),Session('nobody')
    inventory()
    business()
    competition()
    a.reset_check()
    b.reset_check()
    check(obs.sql("select count(*) from operation_requests where status<>'succeeded' or result_reference is null")=='0','unfinished')
    log('complete', coverage=sorted(seen),state=digest(snapshot()), pool='NOT RUN', realAuth='NOT RUN')


if __name__=='__main__':
    try:
        main()
    except Exception as exc:
        # No raw server errors, local paths, environment or request bodies in public logs.
        reason=str(exc) if type(exc) is RuntimeError else type(exc).__name__
        log('failed',stage=phase,reason=reason if re.fullmatch('[A-Za-z0-9_-]+',reason) else 'unexpected')
        sys.exit(1)
    finally:
        for p in clients:
            p.stdin.close()
            try:
                p.wait(timeout=2)
            except subprocess.TimeoutExpired:
                p.terminate()
