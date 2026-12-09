const serverlessExpress = require('@codegenie/serverless-express');
const app = require('./app');

// One instance is reused across invocations, which is how Express keeps its
// router compiled between warm Lambda calls. The adapter resolves in promise
// mode by default, so the handler simply returns what it resolves to.
const instance = serverlessExpress({ app });

exports.handler = (event, context) => {
  // Lambda may otherwise keep the container alive waiting for the Express
  // server's sockets, which are reused rather than closed.
  context.callbackWaitsForEmptyEventLoop = false;

  return instance(event, context);
};
