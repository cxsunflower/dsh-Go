import { BoardError, invalid } from '../collaboration/engine.js';
import { maxRequestBytes } from './service.js';

const base = '/dsh-go/v1/agent-conversations';

export function createAgentConversationRoutes(service, { readBody, send, cliManager }) {
  return async (req, res, url) => {
    const path = url.pathname;
    const cli = path === base + '/cli' && cliManager;
    if ((!cli && ![base, base + '/catalog', base + '/transcript', base + '/settings'].includes(path)) || !service.supported()) return false;
    try {
      let reply;
      if (req.method === 'GET') {
        if (cli) reply = cliManager.status(url.searchParams.get('agent'));
        else if (path === base + '/catalog') reply = await service.catalog();
        else if (path === base + '/settings') reply = await service.vendorSettings();
        else if (path === base + '/transcript') reply = await service.transcript(url.searchParams.get('id'));
        else reply = await service.list(Object.fromEntries(url.searchParams));
      } else if (req.method === 'POST' && (cli || path === base || path === base + '/settings')) {
        if (String(req.headers['content-type']).split(';', 1)[0].trim().toLowerCase() !== 'application/json') {
          req.resume();
          throw new BoardError(415, 'unsupported-media-type', 'Use application/json');
        }
        let input;
        try { input = JSON.parse((await readBody(req, maxRequestBytes)).toString('utf8')); } catch (error) {
          if (error.status === 413) throw new BoardError(413, 'too-large', 'Conversation request is too large');
          throw invalid('Invalid JSON conversation request');
        }
        if (cli) reply = await cliManager.mutate(input);
        else reply = path === base ? await service.mutate(input) : await service.saveVendorSettings(input);
      } else throw new BoardError(405, 'method-not-allowed', 'Method not allowed');
      send(res, 200, reply);
    } catch (error) {
      const known = error instanceof BoardError;
      send(res, known ? error.status : 503, { error: known ? { code: error.code, message: error.message }
        : { code: 'agent-conversations-unavailable', message: 'The host could not complete this conversation operation' } });
    }
    return true;
  };
}
