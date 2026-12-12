// Background worker entry point (same Docker image as the API, started with `node src/worker.js`).
// Placeholder for now: it connects to Redis, reports that it is ready, and shuts down cleanly.
// The BullMQ queues (emails, invoices, webhook side effects, expiring pending orders) arrive in
// later milestones, each with its own connection (`maxRetriesPerRequest: null`; see redis.js).
// It validates the same environment as the API, so MONGODB_URI and CORS_ORIGINS must be set too.

import './config/env.js';
import { logger } from './config/logger.js';
import { connectRedis, disconnectRedis, redis } from './config/redis.js';

const SHUTDOWN_TIMEOUT_MS = 10_000;

const log = logger.child({ component: 'worker' });

redis.once('ready', () => log.info('Worker ready'));
// Keeps retrying in the background if Redis is not reachable yet.
connectRedis();

function exit(code) {
  // eslint-disable-next-line n/no-process-exit -- entry point decides the exit status.
  process.exit(code);
}

let shuttingDown = false;

async function shutdown(reason, code = 0) {
  if (shuttingDown) return;
  shuttingDown = true;
  log.info({ reason }, 'Shutting down');

  setTimeout(() => {
    log.error('Shutdown timed out; forcing exit');
    exit(1);
  }, SHUTDOWN_TIMEOUT_MS).unref();

  try {
    await disconnectRedis();
    log.info('Shutdown complete');
  } catch (err) {
    log.error({ err }, 'Error during shutdown');
    code = 1;
  }
  exit(code);
}

process.on('SIGTERM', () => shutdown('SIGTERM'));
process.on('SIGINT', () => shutdown('SIGINT'));
process.on('unhandledRejection', (err) => {
  log.fatal({ err }, 'Unhandled promise rejection');
  shutdown('unhandledRejection', 1);
});
process.on('uncaughtException', (err) => {
  log.fatal({ err }, 'Uncaught exception');
  shutdown('uncaughtException', 1);
});
