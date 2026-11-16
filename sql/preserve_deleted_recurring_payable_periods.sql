create table public.recurring_payable_exclusions (
  recurring_payable_id uuid not null references public.recurring_payables(id) on delete cascade,
  recurrence_period date not null,
  owner_id uuid not null references auth.users(id) on delete cascade,
  excluded_at timestamptz not null default now(),
  primary key (recurring_payable_id,recurrence_period)
);
alter table public.recurring_payable_exclusions enable row level security;
revoke all on public.recurring_payable_exclusions from public, anon;
grant select,insert on public.recurring_payable_exclusions to authenticated;
create policy owner_select on public.recurring_payable_exclusions for select to authenticated
 using (owner_id=(select auth.uid()));
create policy owner_insert on public.recurring_payable_exclusions for insert to authenticated
 with check (owner_id=(select auth.uid()) and exists (
   select 1 from public.recurring_payables r
   where r.id=recurring_payable_id and r.owner_id=(select auth.uid())
 ));
create or replace function public.delete_payable_with_transactions(p_id uuid)
returns jsonb language plpgsql security invoker set search_path=public
as $body$
declare
  item public.payables;
  current_owner uuid:=auth.uid();
  removed integer;
begin
  if current_owner is null then raise exception 'Usuário não autenticado'; end if;
  select * into item from public.payables where id=p_id and owner_id=current_owner;
  if not found then raise exception 'Conta a pagar não encontrada ou sem permissão'; end if;
  if item.recurring_payable_id is not null then
    perform 1 from public.recurring_payables
      where id=item.recurring_payable_id and owner_id=current_owner for update;
  end if;
  select * into item from public.payables where id=p_id and owner_id=current_owner for update;
  if not found then raise exception 'Conta a pagar não encontrada ou sem permissão'; end if;
  if item.recurring_payable_id is not null and item.recurrence_period is not null then
    insert into public.recurring_payable_exclusions(recurring_payable_id,recurrence_period,owner_id)
      values(item.recurring_payable_id,item.recurrence_period,current_owner)
      on conflict do nothing;
  end if;
  delete from public.transactions
    where owner_id=current_owner and
      ((source_type='payable' and source_id=p_id) or id=item.transaction_id);
  get diagnostics removed=row_count;
  delete from public.payables where id=p_id and owner_id=current_owner;
  if not found then raise exception 'Não foi possível excluir a conta'; end if;
  return jsonb_build_object('deleted',true,'transactions_deleted',removed);
end
$body$;
revoke all on function public.delete_payable_with_transactions(uuid) from public,anon;
grant execute on function public.delete_payable_with_transactions(uuid) to authenticated;
CREATE OR REPLACE FUNCTION public.generate_recurring_payables(p_until date DEFAULT CURRENT_DATE)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  r public.recurring_payables;
  month_cursor date;
  current_month date := date_trunc('month', current_date)::date;
  limit_month date;
  due date;
  created_count integer := 0;
  inserted_count integer;
begin
  if auth.uid() is null then
    raise exception 'Usuário não autenticado';
  end if;

  -- The requested cutoff is monthly, and future competencies must not be created.
  limit_month := least(date_trunc('month', coalesce(p_until,current_date))::date,current_month);

  for r in
    select *
    from public.recurring_payables
    where owner_id = auth.uid() and active = true
    for update
  loop
    -- Recover pending competencies from existing payables rather than trusting
    -- next_due_date, which may have advanced when the prior algorithm skipped a month.
    select greatest(
      date_trunc('month',r.start_date)::date,
      coalesce(
        (max(p.recurrence_period) + interval '1 month')::date,
        date_trunc('month',r.start_date)::date
      )
    )
    into month_cursor
    from public.payables p
    where p.owner_id=r.owner_id
      and p.recurring_payable_id=r.id;

    while month_cursor <= limit_month loop
      if r.end_date is not null and month_cursor > r.end_date then
        update public.recurring_payables
           set active=false, updated_at=now()
         where id=r.id;
        exit;
      end if;

      due := least(
        month_cursor + (r.due_day - 1),
        (month_cursor + interval '1 month - 1 day')::date
      );

      -- On day 1, create all obligations of this competency, even when due later.
      if due >= r.start_date and (r.end_date is null or due <= r.end_date)
         and not exists (
           select 1 from public.recurring_payable_exclusions e
           where e.owner_id=r.owner_id and e.recurring_payable_id=r.id
             and e.recurrence_period=month_cursor
         ) then
        insert into public.payables (
          owner_id,business_id,supplier,category,description,amount,
          issue_date,due_date,status,notes,recurring_payable_id,recurrence_period,
          payment_method,pix_key_type,pix_key,boleto_code
        ) values (
          r.owner_id,r.business_id,r.supplier,r.category,r.description,r.amount,
          current_date,due,'Pendente',r.notes,r.id,month_cursor,
          r.payment_method,r.pix_key_type,r.pix_key,r.boleto_code
        )
        on conflict (recurring_payable_id,recurrence_period)
          where recurring_payable_id is not null
        do nothing;

        get diagnostics inserted_count = row_count;
        created_count := created_count + inserted_count;
      end if;

      month_cursor := (month_cursor + interval '1 month')::date;
    end loop;

    update public.recurring_payables
       set next_due_date=greatest(
         date_trunc('month',r.start_date)::date,
         (limit_month + interval '1 month')::date
       ),
       updated_at=now()
     where id=r.id and active=true;
  end loop;

  return created_count;
end
$function$

