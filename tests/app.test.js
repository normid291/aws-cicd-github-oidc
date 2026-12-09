const request = require('supertest');
const app = require('../src/app');

describe('HTTP routes', () => {
  test('GET / returns the greeting', async () => {
    const response = await request(app).get('/');
    expect(response.statusCode).toBe(200);
    expect(response.body.message).toBe('this assertion is deliberately wrong');
    expect(response.body.version).toBe('1.0.0');
  });

  test('GET /health reports healthy', async () => {
    const response = await request(app).get('/health');
    expect(response.statusCode).toBe(200);
    expect(response.body.status).toBe('healthy');
    expect(response.body.uptime).toBeGreaterThanOrEqual(0);
  });

  test('GET /api/info reports the runtime', async () => {
    const response = await request(app).get('/api/info');
    expect(response.statusCode).toBe(200);
    expect(response.body.nodeVersion).toMatch(/^v\d+\./);
    expect(response.body).toHaveProperty('platform');
    expect(response.body).toHaveProperty('region');
  });

  test('GET /version reports a commit', async () => {
    const response = await request(app).get('/version');
    expect(response.statusCode).toBe(200);
    expect(typeof response.body.commit).toBe('string');
    expect(response.body.commit.length).toBeGreaterThan(0);
  });

  test('an unknown path returns JSON 404', async () => {
    const response = await request(app).get('/does-not-exist');
    expect(response.statusCode).toBe(404);
    expect(response.body.error).toBe('not found');
  });

  test('the framework name is not advertised', async () => {
    const response = await request(app).get('/');
    expect(response.headers['x-powered-by']).toBeUndefined();
  });
});
