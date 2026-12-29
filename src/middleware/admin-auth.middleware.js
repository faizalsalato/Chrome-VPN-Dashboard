const crypto = require('crypto');

/**
 * Autenticação da página /admin/ por token compartilhado.
 *
 * O token vem em `?token=…`. Três decisões que valem explicação:
 *
 * 1. O token NÃO fica na URL depois do primeiro acesso. Ele é trocado por um
 *    cookie httpOnly e o browser é redirecionado para /admin/ limpo. Token em
 *    URL vaza por histórico, Referer e log de proxy — e este token dá acesso a
 *    start/stop/delete de instância.
 *
 * 2. O cookie não guarda o token: guarda um HMAC dele. Se o cookie vazar, não
 *    entrega o segredo.
 *
 * 3. A comparação é timing-safe. Comparar strings com `===` vaza o tamanho do
 *    prefixo correto pelo tempo de resposta.
 */

// Sem fallback fixo: antes vivia um valor no código, então qualquer um que
// lesse o repositório entrava no /admin/ de qualquer host. Sem env, a página
// só abre com o login do painel (JWT) — e o setup.sh escreve ADMIN_PAGE_TOKEN
// no unit.
const TOKEN = String(process.env.ADMIN_PAGE_TOKEN || '').trim();
const COOKIE_NAME = 'admin_page';
const COOKIE_MAX_AGE = 12 * 60 * 60; // 12h

/** Valor do cookie: HMAC do token. Constante para um dado token. */
function cookieValue() {
  return crypto.createHmac('sha256', TOKEN).update('admin-page-v1').digest('hex');
}

/** Comparação timing-safe entre dois segredos. */
function safeEqual(a, b) {
  const ha = crypto.createHash('sha256').update(String(a)).digest();
  const hb = crypto.createHash('sha256').update(String(b)).digest();
  return crypto.timingSafeEqual(ha, hb);
}

/** O token informado confere? Sem token configurado, nada confere. */
function tokenMatches(candidate) {
  if (!TOKEN || !candidate) return false;
  return safeEqual(candidate, TOKEN);
}

/** Lê um cookie do cabeçalho sem depender de cookie-parser. */
function readCookie(req, name) {
  const raw = req.headers.cookie;
  if (!raw) return null;
  for (const part of raw.split(';')) {
    const i = part.indexOf('=');
    if (i === -1) continue;
    if (part.slice(0, i).trim() === name) {
      return decodeURIComponent(part.slice(i + 1).trim());
    }
  }
  return null;
}

/** A requisição já tem sessão de admin válida? */
function hasSession(req) {
  if (!TOKEN) return false; // HMAC com chave vazia seria computável por qualquer um.
  const cookie = readCookie(req, COOKIE_NAME);
  if (!cookie) return false;
  return safeEqual(cookie, cookieValue());
}

/** O cabeçalho Authorization traz um JWT válido do painel? */
function hasPanelJwt(req) {
  const header = req.headers.authorization;
  if (typeof header !== 'string' || !header.startsWith('Bearer ')) return false;
  const authService = require('../services/auth.service');
  return authService.verifyToken(header.slice('Bearer '.length).trim()) !== null;
}

/**
 * Middleware das rotas /api/admin/*.
 * Aceita, em ordem: cookie de sessão da /admin/, JWT do login do painel
 * (`Authorization: Bearer`, o mesmo token do frontend) ou o token cru no
 * cabeçalho `X-Admin-Token`. O JWT faz o `/admin/versoes` funcionar sem token
 * na URL.
 */
function requireAdmin(req, res, next) {
  if (hasSession(req)) return next();
  if (hasPanelJwt(req)) return next();

  const header = req.headers['x-admin-token'];
  if (tokenMatches(header)) return next();

  return res.status(401).json({
    error: 'Unauthorized',
    message: 'Token de administração ausente ou inválido'
  });
}

module.exports = {
  TOKEN,
  COOKIE_NAME,
  COOKIE_MAX_AGE,
  cookieValue,
  tokenMatches,
  hasSession,
  hasPanelJwt,
  readCookie,
  requireAdmin
};
