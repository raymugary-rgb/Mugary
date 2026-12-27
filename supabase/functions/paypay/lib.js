// Protocolo da API PayPay AO (RSA 1024, SHA1withRSA, biz_content cifrado com a chave privada).
// Documentação: https://portal.paypayafrica.com/dist/guide/apidoc_pt.html
import crypto from 'node:crypto';
import { Buffer } from 'node:buffer';

export function pem(key, type) {
  const k = String(key || '').replace(/\\n/g, '\n').trim();
  if (k.includes('-----BEGIN')) return k;
  return `-----BEGIN ${type}-----\n${k.replace(/\s+/g, '').match(/.{1,64}/g).join('\n')}\n-----END ${type}-----`;
}

// Cifra em blocos de (tamanho da chave - 11) bytes, padding PKCS#1 v1.5.
export function encryptBiz(obj, privateKey) {
  const key = crypto.createPrivateKey(pem(privateKey, 'PRIVATE KEY'));
  const size = Math.ceil(key.asymmetricKeyDetails?.modulusLength / 8 || 128) - 11;
  const data = Buffer.from(JSON.stringify(obj), 'utf8'), out = [];
  for (let i = 0; i < data.length; i += size)
    out.push(crypto.privateEncrypt({ key, padding: crypto.constants.RSA_PKCS1_PADDING }, data.subarray(i, i + size)));
  return Buffer.concat(out).toString('base64');
}

export const signingString = (p) => Object.keys(p)
  .filter((k) => k !== 'sign' && k !== 'sign_type' && p[k] !== '' && p[k] != null)
  .sort().map((k) => `${k}=${p[k]}`).join('&');

export const sign = (p, privateKey) => crypto.createSign('RSA-SHA1').update(signingString(p), 'utf8')
  .sign(pem(privateKey, 'PRIVATE KEY'), 'base64');

export const verify = (p, publicKey) => !!p.sign && crypto.createVerify('RSA-SHA1').update(signingString(p), 'utf8')
  .verify(pem(publicKey, 'PUBLIC KEY'), p.sign, 'base64');

// Data e hora de Angola (GMT+1).
export const angolaTime = (d = new Date()) => new Date(d.getTime() + 3600e3).toISOString().slice(0, 19).replace('T', ' ');

export function envelope(service, biz, cfg) {
  const p = {
    charset: 'UTF-8', biz_content: encryptBiz(biz, cfg.privateKey), partner_id: cfg.partnerId, service,
    request_no: crypto.randomUUID().replace(/-/g, ''), format: 'JSON', language: 'pt', version: '1.0',
    timestamp: angolaTime(), sign_type: 'RSA',
  };
  p.sign = sign(p, cfg.privateKey);
  return p;
}

export function tradeBiz({ channel, outTradeNo, total, subject, ip, phone }, cfg) {
  const amount = String(total);
  const biz = {
    cashier_type: 'SDK', payer_ip: ip, sale_product_code: cfg.productCode,
    timeout_express: channel === 'Referência Multicaixa' ? '24h' : '40m',
    trade_info: {
      currency: 'AOA', out_trade_no: outTradeNo, payee_identity: cfg.partnerId, payee_identity_type: '1',
      price: amount, quantity: '1', subject, total_amount: amount,
    },
  };
  if (channel === 'Multicaixa Express') biz.pay_method = { pay_product_code: '31', amount, bank_code: 'MUL', phone_num: phone };
  if (channel === 'Referência Multicaixa') biz.pay_method = { pay_product_code: '31', amount, bank_code: 'REF' };
  return biz;
}
