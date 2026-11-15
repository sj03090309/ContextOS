#!/usr/bin/env python3
"""MCP regression checks for recovery/freshness using disposable projects only.

Dashboard persistence failures are exercised by SavingsReliabilityTests, which
also verifies that a failed read cannot overwrite the last successful snapshot.
"""
import argparse
import json
import os
from pathlib import Path
import tempfile

from benchmark_context import MCP


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--binary', required=True)
    parser.add_argument('--output', type=Path)
    args = parser.parse_args()
    checks = []
    server = MCP(args.binary)
    try:
        server.request('initialize', {'protocolVersion': '2024-11-05', 'capabilities': {},
                                     'clientInfo': {'name': 'reliability-regression', 'version': '1'}})
        server.process.stdin.write(json.dumps({'jsonrpc': '2.0', 'method': 'notifications/initialized'}) + '\n')
        server.process.stdin.flush()
        with tempfile.TemporaryDirectory(prefix='contextos-reliability-') as temporary:
            base = Path(temporary)
            project = base / 'project'
            project.mkdir()
            source = project / 'entry.py'
            source.write_text('def oldsymbol():\n    return 12\n')
            original = source.stat()
            server.call('index_project', project)
            for name, atomic in [('newsymbol', False), ('lastvalue', True)]:
                target = project / 'replacement.tmp' if atomic else source
                target.write_text(f'def {name}():\n    return 34\n')
                os.utime(target, ns=(original.st_atime_ns, original.st_mtime_ns))
                if atomic:
                    target.replace(source)
                text, _ = server.call('read_optimized', project, query=name, token_budget=1000, fresh=True)
                assert f'def {name}' in text and 'return 34' in text, text
                checks.append('preserved mtime and size: ' + ('atomic replacement' if atomic else 'in-place edit'))

            index = project / '.contextos/index.sqlite'
            damaged = b'CORRUPT-DERIVED-INDEX'
            index.write_bytes(damaged)
            server.call('index_project', project)
            text, _ = server.call('read_optimized', project, query='lastvalue', token_budget=1000, fresh=True)
            assert 'return 34' in text, text
            backups = list(index.parent.glob('index-recovery-*/index.sqlite'))
            assert len(backups) == 1 and backups[0].read_bytes() == damaged
            checks.append('force reindex preserves damaged index and restores usable code')

            source_before = source.read_bytes()
            index.write_bytes(damaged)
            text, _ = server.call('read_optimized', project, query='lastvalue', token_budget=1000, fresh=True)
            assert 'return 34' in text and source.read_bytes() == source_before
            checks.append('ordinary query also recovers corruption without changing source')

            linked = base / 'linked'
            (linked / '.contextos').mkdir(parents=True)
            protected = base / 'preserve.bin'
            protected.write_bytes(b'KEEP_PRIVATE_FIXTURE')
            (linked / '.contextos/index.sqlite').symlink_to(protected)
            result, _ = server.request('tools/call', {'name': 'index_project', 'arguments': {'path': str(linked)}})
            assert result.get('isError') and protected.read_bytes() == b'KEEP_PRIVATE_FIXTURE'
            assert not list((linked / '.contextos').glob('index-recovery-*'))
            checks.append('unsafe linked index rejected and destination preserved')

            swift = base / 'swift'
            (swift / 'Sources/App').mkdir(parents=True)
            (swift / 'Package.swift').write_text('// Swift package fixture\n')
            (swift / 'Sources/App/Checkout.swift').write_text(
                'func completePurchase(gateway: PaymentGateway) -> Bool {\n'
                '    gateway.authorize(amount: 1250)\n}\n')
            (swift / 'Sources/App/PaymentGateway.swift').write_text(
                'struct PaymentGateway {\n    func authorize(amount: Int) -> Bool {\n'
                '        return amount < 1000 // REQUIRED_PAYMENT_LIMIT\n    }\n}\n')
            text, _ = server.call('read_optimized', swift, query='completePurchase', token_budget=8000, fresh=True)
            assert 'REQUIRED_PAYMENT_LIMIT' in text, text
            checks.append('Swift parameter receiver includes required method implementation')
    finally:
        server.close()
    result = {'passed': len(checks), 'checks': checks,
              'scope': 'Disposable projects and isolated account/analytics state; no real database faults injected.'}
    if args.output:
        args.output.write_text(json.dumps(result, ensure_ascii=False, indent=2) + '\n')
    print(json.dumps(result, ensure_ascii=False, indent=2))


if __name__ == '__main__':
    main()
