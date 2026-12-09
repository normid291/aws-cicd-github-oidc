const { handler } = require('../src/lambda');

// A Lambda function URL delivers payload format 2.0. Driving the real handler
// with this shape is what makes the local test and the deployed function the
// same code path, instead of testing Express and hoping the adapter works.
function functionUrlEvent(path, method = 'GET') {
  return {
    version: '2.0',
    routeKey: '$default',
    rawPath: path,
    rawQueryString: '',
    headers: { host: 'example.lambda-url.eu-west-2.on.aws' },
    requestContext: {
      accountId: '123456789012',
      domainName: 'example.lambda-url.eu-west-2.on.aws',
      domainPrefix: 'example',
      http: {
        method,
        path,
        protocol: 'HTTP/1.1',
        sourceIp: '203.0.113.10',
        userAgent: 'jest'
      },
      requestId: 'test-request',
      routeKey: '$default',
      stage: '$default',
      time: '01/Jan/2026:00:00:00 +0000',
      timeEpoch: 0
    },
    isBase64Encoded: false
  };
}

const context = { callbackWaitsForEmptyEventLoop: true };

describe('Lambda handler', () => {
  test('serves GET /version through the adapter', async () => {
    const response = await handler(functionUrlEvent('/version'), context);
    expect(response.statusCode).toBe(200);
    const body = JSON.parse(response.body);
    expect(typeof body.commit).toBe('string');
    expect(body.source).toBe('unbuilt');
  });

  test('serves GET /health through the adapter', async () => {
    const response = await handler(functionUrlEvent('/health'), context);
    expect(response.statusCode).toBe(200);
    expect(JSON.parse(response.body).status).toBe('healthy');
  });

  test('releases the event loop for the container to be frozen', async () => {
    await handler(functionUrlEvent('/health'), context);
    expect(context.callbackWaitsForEmptyEventLoop).toBe(false);
  });

  test('passes a 404 through the adapter', async () => {
    const response = await handler(functionUrlEvent('/nope'), context);
    expect(response.statusCode).toBe(404);
  });
});
