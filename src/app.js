const express = require('express');
const buildInfo = require('./build-info');
const pkg = require('../package.json');

const app = express();

// The framework advertises itself in a header by default. There is no reason
// to hand that to the internet on a public endpoint.
app.disable('x-powered-by');
app.use(express.json());

app.get('/', (req, res) => {
  res.json({
    message: 'Hello from the CI/CD pipeline',
    version: pkg.version
  });
});

app.get('/health', (req, res) => {
  res.json({
    status: 'healthy',
    uptime: process.uptime()
  });
});

app.get('/api/info', (req, res) => {
  res.json({
    environment: process.env.NODE_ENV || 'development',
    nodeVersion: process.version,
    platform: process.platform,
    region: process.env.AWS_REGION || 'local'
  });
});

// This endpoint is the point of the whole repository. build-info.json is
// written by scripts/build.sh and travels inside the deployment package, so
// the commit it reports is the commit whose code is actually running.
app.get('/version', (req, res) => {
  res.json(buildInfo);
});

app.use((req, res) => {
  res.status(404).json({ error: 'not found', path: req.path });
});

// eslint-disable-next-line no-unused-vars
app.use((err, req, res, next) => {
  res.status(500).json({ error: 'internal error' });
});

module.exports = app;
