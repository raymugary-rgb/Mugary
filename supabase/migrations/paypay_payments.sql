create table private.pay_config(one boolean primary key default true check (one), paypay_on boolean not null default false);
insert into private.pay_config default values;

create table public.payments(
  order_id bigint primary key references public.orders(id) on delete cascade,
  out_trade_no text not null unique, channel text not null, status text not null default 'PENDENTE',
  trade_no text not null default '', link text not null default '', entity text not null default '', reference text not null default '',
  expires_at timestamptz not null, updated_at timestamptz not null default now());
alter table public.payments enable row level security;
revoke all on public.payments from anon, authenticated;
grant select on public.payments to authenticated;
create policy payments_read on public.payments for select to authenticated
  using (private.is_admin() or exists (select 1 from public.orders o where o.id = order_id and o.buyer = (select auth.uid())));

create or replace function private.create_order(p_listing bigint, p_delivery text, p_point text, p_address text, p_verify boolean, p_pay text)
returns bigint language plpgsql security definer set search_path to '' as $$
declare me uuid := auth.uid(); l public.listings; v_price int; v_total int; v_id bigint; v_status text := 'Paga';
begin
  if me is null then raise exception 'Entre na sua conta'; end if;
  if (select paypay_on from private.pay_config) then
    if p_pay not in ('PayPay','Multicaixa Express','Referência Multicaixa') then raise exception 'Forma de pagamento inválida'; end if;
    if (select count(*) from public.orders where buyer = me and status = 'Aguarda pagamento') >= 3 then
      raise exception 'Tem pagamentos por concluir. Pague ou cancele primeiro'; end if;
    v_status := 'Aguarda pagamento';
  end if;
  select * into l from public.listings where id = p_listing for update;
  if not found or l.status <> 'active' or l.blocked then raise exception 'Este artigo já não está disponível'; end if;
  if l.seller = me then raise exception 'Não pode comprar o seu próprio artigo'; end if;
  if p_delivery = 'Ponto de recolha' and p_point not in ('Ponto Talatona (exemplo)','Ponto Kilamba (exemplo)','Ponto Maianga (exemplo)') then raise exception 'Ponto inválido'; end if;
  if p_delivery = 'Entrega ao domicílio' and coalesce(trim(p_address),'') = '' then raise exception 'Indique a morada'; end if;
  select least(l.price, m.offer) into v_price from public.messages m join public.conversations c on c.id = m.conversation_id
    where c.listing_id = l.id and c.buyer = me and m.offer_status = 'accepted' order by m.id desc limit 1;
  v_price := coalesce(v_price, l.price);
  v_total := v_price + round(v_price * 0.05 + 200)
    + case p_delivery when 'Ponto de recolha' then 1500 when 'Entrega ao domicílio' then 3000 else 0 end
    + case when p_verify then 5000 else 0 end;
  update public.listings set status = 'sold' where id = l.id;
  insert into public.orders(listing_id,buyer,seller,title,price,total,delivery,point,verify,pay,status)
    values (l.id, me, l.seller, l.title, v_price, v_total, p_delivery,
      case when p_delivery = 'Ponto de recolha' then p_point else '' end, coalesce(p_verify,false), left(p_pay,40), v_status)
    returning id into v_id;
  insert into public.order_codes values (v_id, lpad(floor(random()*1000000)::int::text, 6, '0'));
  insert into public.order_addresses values (v_id, left(coalesce(p_address,''),200));
  insert into public.order_events(order_id,status) values (v_id, v_status);
  return v_id;
end $$;

create or replace function private.notify_order() returns trigger language plpgsql security definer set search_path to '' as $$
begin
  insert into public.notifications(user_id, body)
  select u, o.track || ' (' || o.title || '): ' || case
    when new.status = 'Paga' then case when u = o.seller then 'vendido e pago! Prepare a encomenda' else 'compra registada' end
    when new.status = 'Aguarda pagamento' then case when u = o.seller then 'há um comprador a pagar, ainda não entregue' else 'conclua o pagamento' end
    else new.status end
  from public.orders o, unnest(array[o.buyer, o.seller]) u where o.id = new.order_id;
  return new;
end $$;

-- Funções usadas apenas pela Edge Function (chave de serviço).
create function public.pay_mode(p_on boolean) returns void language sql security definer set search_path to '' as
$$ update private.pay_config set paypay_on = p_on where one and paypay_on is distinct from p_on $$;

create function public.pay_abandon(p_order bigint) returns void language plpgsql security definer set search_path to '' as $$
declare o public.orders;
begin
  select * into o from public.orders where id = p_order for update;
  if not found or o.status <> 'Aguarda pagamento' then return; end if;
  update public.orders set status = 'Cancelada' where id = o.id;
  insert into public.order_events(order_id,status) values (o.id, 'Cancelada');
  update public.listings set status = 'active' where id = o.listing_id and status = 'sold';
end $$;

create function public.pay_settle(p_out text, p_result text) returns void language plpgsql security definer set search_path to '' as $$
declare p public.payments; o public.orders;
begin
  select * into p from public.payments where out_trade_no = p_out for update;
  if not found then return; end if;
  select * into o from public.orders where id = p.order_id for update;
  if p_result = 'paid' then
    -- Pagamento que chega depois do cancelamento fica PAGO e é reembolsado.
    if p.status in ('PENDENTE','FECHADO') then update public.payments set status = 'PAGO', updated_at = now() where order_id = o.id; end if;
    if o.status = 'Aguarda pagamento' then
      update public.orders set status = 'Paga' where id = o.id;
      insert into public.order_events(order_id,status) values (o.id, 'Paga');
    end if;
  elsif p_result = 'failed' and p.status = 'PENDENTE' then
    update public.payments set status = 'FECHADO', updated_at = now() where order_id = o.id;
    perform public.pay_abandon(o.id);
  end if;
end $$;

create function public.pay_expired() returns table(order_id bigint, out_trade_no text) language sql security definer set search_path to '' as $$
  select o.id, p.out_trade_no from public.orders o left join public.payments p on p.order_id = o.id
  where o.status = 'Aguarda pagamento'
    and (p.expires_at < now() or (p.order_id is null and (select max(e.at) from public.order_events e where e.order_id = o.id) < now() - interval '5 minutes'))
  limit 5 $$;

create function public.pay_refunds_due() returns table(order_id bigint, out_trade_no text, total int, status text) language sql security definer set search_path to '' as $$
  select o.id, p.out_trade_no, o.total, p.status from public.payments p join public.orders o on o.id = p.order_id
  where o.status in ('Cancelada','Reembolsada')
    and (p.status = 'PAGO' or (p.status = 'REEMBOLSO_FALHOU' and p.updated_at < now() - interval '1 hour'))
  limit 5 $$;

revoke all on function public.pay_mode(boolean), public.pay_abandon(bigint), public.pay_settle(text,text), public.pay_expired(), public.pay_refunds_due() from public, anon, authenticated;
grant execute on function public.pay_mode(boolean), public.pay_abandon(bigint), public.pay_settle(text,text), public.pay_expired(), public.pay_refunds_due() to service_role;

alter publication supabase_realtime add table public.payments;
