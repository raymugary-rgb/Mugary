// Pagamentos PayPay: checkout, verificação, cancelamento, reembolso e notificação assíncrona.
// As chaves ficam só nos segredos do Supabase, nunca no site.
import { createClient } from 'jsr:@supabase/supabase-js@2';
import { envelope, tradeBiz, verify } from './lib.js';

const env = (k: string) => Deno.env.get(k) || '';
const cfg = {
  url: env('PAYPAY_API_URL'), partnerId: env('PAYPAY_PARTNER_ID'), productCode: env('PAYPAY_SALE_PRODUCT_CODE'),
  privateKey: env('PAYPAY_PRIVATE_KEY'), publicKey: env('PAYPAY_PUBLIC_KEY'), format: env('PAYPAY_FORMATO') || 'json',
};
const configured = !!(cfg.url && cfg.partnerId && cfg.productCode && cfg.privateKey && cfg.publicKey);
const db = createClient(env('SUPABASE_URL'), env('SUPABASE_SERVICE_ROLE_KEY'));
const CHANNELS = ['PayPay', 'Multicaixa Express', 'Referência Multicaixa'];
const CORS = {
  'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Methods': 'POST, OPTIONS',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
};
const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });
const text = (body: string, status = 200) => new Response(body, { status, headers: { 'Content-Type': 'text/plain' } });

async function call(service: string, biz: Record<string, unknown>) {
  const p = envelope(service, biz, cfg) as Record<string, string>;
  const form = cfg.format === 'form';
  const body = form ? new URLSearchParams(p).toString()
    : JSON.stringify(Object.fromEntries(Object.entries(p).map(([k, v]) => [k, encodeURIComponent(v)])));
  const res = await fetch(cfg.url, {
    method: 'POST', body, signal: AbortSignal.timeout(25000),
    headers: { 'Content-Type': form ? 'application/x-www-form-urlencoded' : 'application/json' },
  });
  const out = await res.json();
  if (out.code !== 'S0001') {
    console.error('PayPay', service, out.code, out.sub_code, out.msg, out.sub_msg);
    throw new Error(out.sub_msg || out.msg || 'O PayPay recusou o pedido');
  }
  return typeof out.biz_content === 'string' ? JSON.parse(out.biz_content) : (out.biz_content || {});
}

async function settle(out: string, result: 'paid' | 'failed') {
  const { error } = await db.rpc('pay_settle', { p_out: out, p_result: result });
  if (error) throw error;
}

// A resposta de trade_query é a fonte de verdade sobre o estado.
async function query(out: string) {
  const r = await call('trade_query', { out_trade_no: out });
  return String(r.status || r.trade_status || '');
}

async function check(out: string) {
  const status = await query(out);
  if (status === 'TRADE_FINISHED') await settle(out, 'paid');
  else if (status === 'TRADE_CLOSED') await settle(out, 'failed');
  return status;
}

async function checkTopup(out: string) {
  const status = await query(out);
  const result = status === 'TRADE_FINISHED' ? 'paid' : status === 'TRADE_CLOSED' ? 'failed' : '';
  if (result) { const { error } = await db.rpc('topup_settle', { p_out: out, p_result: result }); if (error) throw error; }
  return status;
}

async function refunds() {
  const { data } = await db.rpc('pay_refunds_due');
  for (const r of data || []) {
    // Reservar a linha antes de chamar o PayPay evita dois reembolsos em simultâneo.
    const claim = await db.from('payments').update({ status: 'A_REEMBOLSAR', updated_at: new Date().toISOString() })
      .eq('order_id', r.order_id).eq('status', r.status).select('order_id');
    if (!claim.data?.length) continue;
    let status = 'REEMBOLSADO';
    try {
      await call('trade_refund', { orig_out_trade_no: r.out_trade_no, out_trade_no: 'R' + r.out_trade_no, refund_amount: String(r.total) });
    } catch (e) {
      console.error('reembolso', r.out_trade_no, e);
      status = 'REEMBOLSO_FALHOU';
    }
    await db.from('payments').update({ status, updated_at: new Date().toISOString() }).eq('order_id', r.order_id);
  }
}

async function sweep() {
  const { data } = await db.rpc('pay_expired');
  for (const r of data || []) {
    try {
      if (!r.out_trade_no) { await db.rpc('pay_abandon', { p_order: r.order_id }); continue; }
      const status = await check(r.out_trade_no);
      if (status !== 'TRADE_FINISHED' && status !== 'TRADE_CLOSED') {
        await call('trade_close', { out_trade_no: r.out_trade_no });
        await settle(r.out_trade_no, 'failed');
      }
    } catch (e) { console.error('limpeza', r.order_id, e); }
  }
  await refunds();
}

async function notification(req: Request) {
  const p = Object.fromEntries(new URLSearchParams(await req.text()));
  if (!configured || !verify(p, cfg.publicKey)) return text('assinatura inválida', 400);
  const { data: top } = await db.from('topups').select('amount').eq('out_trade_no', p.out_trade_no).maybeSingle();
  if (top) {
    if (p.status === 'TRADE_FINISHED' && Number(p.amount) !== Number(top.amount)) return text('valor diferente', 400);
    const status = await checkTopup(p.out_trade_no);
    if (p.status === 'TRADE_FINISHED' && status !== 'TRADE_FINISHED') return text('por confirmar', 409);
    return text('success');
  }
  const { data: pay } = await db.from('payments').select('order_id, orders(total)').eq('out_trade_no', p.out_trade_no).maybeSingle();
  if (!pay) return text('success'); // reembolsos e pedidos que não são nossos
  if (p.status === 'TRADE_FINISHED') {
    const total = Number((pay as any).orders?.total);
    if (Number(p.amount) !== total) { console.error('valor diferente', p.out_trade_no, p.amount, total); return text('valor diferente', 400); }
    if (await check(p.out_trade_no) !== 'TRADE_FINISHED') return text('por confirmar', 409);
    await refunds();
  } else if (p.status === 'TRADE_CLOSED') await check(p.out_trade_no);
  return text('success');
}

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  try {
    if ((req.headers.get('content-type') || '').includes('application/x-www-form-urlencoded')) return await notification(req);
    if (req.method !== 'POST') return json({ error: 'método não permitido' }, 405);
    const body = await req.json();
    await db.rpc('pay_mode', { p_on: configured });
    if (body.action === 'estado') { if (configured) await sweep(); return json({ configured }); }
    if (!configured) return json({ configured: false });

    const auth = req.headers.get('authorization') || '';
    const user = createClient(env('SUPABASE_URL'), env('SUPABASE_ANON_KEY'), { global: { headers: { Authorization: auth } } });
    const { data: who } = await user.auth.getUser(auth.replace('Bearer ', ''));
    if (!who?.user) return json({ error: 'Entre na sua conta' }, 401);

    if (body.action === 'checkout') {
      if (!CHANNELS.includes(body.pay)) return json({ error: 'Forma de pagamento inválida' }, 400);
      const phone = String(body.phone || '').replace(/\D/g, '').replace(/^244/, '');
      if (body.pay === 'Multicaixa Express' && !/^9\d{8}$/.test(phone)) return json({ error: 'Indique o número do Multicaixa Express (9 dígitos)' }, 400);
      await sweep();
      const made = await user.rpc('create_order', {
        p_listing: body.listing, p_delivery: body.delivery, p_point: body.point, p_address: body.address,
        p_verify: !!body.verify, p_pay: body.pay,
      });
      if (made.error) return json({ error: made.error.message }, 400);
      const { data: order } = await db.from('orders').select('id, track, total, title').eq('id', made.data).single();
      const out = order!.track.replace('-', '') + 'P' + order!.id;
      const hours = body.pay === 'Referência Multicaixa' ? 24 : 40 / 60;
      const saved = await db.from('payments').insert({ order_id: order!.id, out_trade_no: out, channel: body.pay, expires_at: new Date(Date.now() + hours * 3600e3).toISOString() });
      if (saved.error) { await db.rpc('pay_abandon', { p_order: order!.id }); throw saved.error; }
      try {
        const r = await call('instant_trade', tradeBiz({
          channel: body.pay, outTradeNo: out, total: order!.total, phone,
          subject: ('Mugary ' + order!.track).slice(0, 60),
          ip: (req.headers.get('x-forwarded-for') || '').split(',')[0].trim() || '127.0.0.1',
        }, cfg));
        await db.from('payments').update({ trade_no: r.trade_no || '', link: r.dynamic_link || '', entity: String(r.entity_id || ''), reference: String(r.reference_id || '') }).eq('order_id', order!.id);
      } catch (e) {
        // Sem resposta não sabemos se o pedido chegou: tentar fechar antes de libertar o artigo.
        await call('trade_close', { out_trade_no: out }).catch(() => {});
        await settle(out, 'failed');
        return json({ error: 'Não foi possível iniciar o pagamento. ' + (e as Error).message }, 502);
      }
      return json({ configured: true, order: order!.id });
    }

    if (body.action === 'deposito') {
      const amount = Math.round(Number(body.amount));
      const phone = String(body.phone || '').replace(/\D/g, '').replace(/^244/, '');
      if (!CHANNELS.includes(body.pay)) return json({ error: 'Forma de pagamento inválida' }, 400);
      if (!(amount >= 500 && amount <= 500000)) return json({ error: 'Deposite entre 500 e 500 000 Kz' }, 400);
      if (body.pay === 'Multicaixa Express' && !/^9\d{8}$/.test(phone)) return json({ error: 'Indique o número do Multicaixa Express (9 dígitos)' }, 400);
      const open = await db.from('topups').select('id').eq('user_id', who.user.id).eq('status', 'PENDENTE').gt('expires_at', new Date().toISOString());
      if ((open.data?.length || 0) >= 3) return json({ error: 'Tem depósitos por concluir. Aguarde ou pague primeiro.' }, 400);
      const out = 'DEP' + crypto.randomUUID().replace(/-/g, '').slice(0, 20);
      const hours = body.pay === 'Referência Multicaixa' ? 24 : 40 / 60;
      const made = await db.from('topups').insert({ user_id: who.user.id, amount, channel: body.pay, out_trade_no: out, expires_at: new Date(Date.now() + hours * 3600e3).toISOString() });
      if (made.error) throw made.error;
      try {
        const r = await call('instant_trade', tradeBiz({
          channel: body.pay, outTradeNo: out, total: amount, phone, subject: 'Mugary deposito',
          ip: (req.headers.get('x-forwarded-for') || '').split(',')[0].trim() || '127.0.0.1',
        }, cfg));
        await db.from('topups').update({ link: r.dynamic_link || '', entity: String(r.entity_id || ''), reference: String(r.reference_id || '') }).eq('out_trade_no', out);
      } catch (e) {
        await call('trade_close', { out_trade_no: out }).catch(() => {});
        await db.rpc('topup_settle', { p_out: out, p_result: 'failed' });
        return json({ error: 'Não foi possível iniciar o depósito. ' + (e as Error).message }, 502);
      }
      return json({ configured: true });
    }

    if (body.action === 'dep_verificar') {
      const { data: top } = await db.from('topups').select('out_trade_no, user_id').eq('id', body.topup).maybeSingle();
      if (!top || top.user_id !== who.user.id) return json({ error: 'Depósito não encontrado' }, 404);
      return json({ configured: true, status: await checkTopup(top.out_trade_no) });
    }

    if (body.action === 'verificar' || body.action === 'cancelar') {
      const { data: pay } = await db.from('payments').select('out_trade_no, orders!inner(buyer, status)').eq('order_id', body.order).maybeSingle();
      if (!pay || (pay as any).orders.buyer !== who.user.id) return json({ error: 'Pagamento não encontrado' }, 404);
      let status = await check(pay.out_trade_no);
      if (body.action === 'cancelar' && status !== 'TRADE_FINISHED' && status !== 'TRADE_CLOSED') {
        await call('trade_close', { out_trade_no: pay.out_trade_no });
        await settle(pay.out_trade_no, 'failed');
        status = 'TRADE_CLOSED';
      }
      await refunds();
      return json({ configured: true, status });
    }

    if (body.action === 'reembolsar') { await refunds(); return json({ configured: true }); }
    return json({ error: 'acção desconhecida' }, 400);
  } catch (e) {
    console.error(e);
    return json({ error: 'Falha na comunicação com o sistema de pagamentos. Tente novamente.' }, 500);
  }
});
