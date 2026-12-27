# Mugary Business

Marketplace para Angola. Contas, anúncios, fotografias, mensagens, encomendas e administração no Supabase; pagamentos PayPay prontos a ligar (sem chaves, funciona em modo de teste).
O site é o ficheiro `index.html`.

## Ligar o PayPay

A função `supabase/functions/paypay` trata dos pagamentos. Definir no Supabase (Edge Functions → Secrets), nunca no código:

- `PAYPAY_API_URL`, `PAYPAY_PARTNER_ID`, `PAYPAY_SALE_PRODUCT_CODE` (dados pela PayPay após o contrato)
- `PAYPAY_PRIVATE_KEY` (a sua chave privada RSA de 1024 bits) e `PAYPAY_PUBLIC_KEY` (a chave pública da PayPay)
- `PAYPAY_FORMATO` (opcional): `form` se a API não aceitar JSON

URL de notificação a registar no portal PayPay: `https://qhftqqlbfnehatzanfdp.supabase.co/functions/v1/paypay`
