"""应用包只传一次共享层。按 Docker save 配置中的未压缩层摘要匹配，不解包文件系统。"""
import json
import sys
import tarfile


def layers(archive):
    result = {}
    for image in json.load(archive.extractfile('manifest.json')):
        config = json.load(archive.extractfile(image['Config']))
        ids = config['rootfs']['diff_ids']
        if len(ids) != len(image['Layers']):
            raise ValueError('镜像层数量不符')
        for name, digest in zip(image['Layers'], ids):
            if result.setdefault(name, digest) != digest:
                raise ValueError('镜像层摘要冲突')
    return result


def transfer(mode, source, edge, target):
    donors = {digest: name for name, digest in layers(edge).items()}
    shared = {name: donors[digest] for name, digest in layers(source).items() if digest in donors}
    # 不同存储驱动可能以不同压缩方式保存同一层。此时用 Docker 的 manifest.json
    # 导入，保留原始配置和层顺序，避免引用与补回内容不符的 OCI 压缩摘要。
    legacy = any(name != donor for name, donor in shared.items())
    for member in source:
        if member.name in shared:
            if mode == 'pack':
                continue
            raise ValueError('应用包含重复的公共层')
        if mode == 'load' and legacy and member.name in ('index.json', 'oci-layout'):
            continue
        target.addfile(member, source.extractfile(member) if member.isfile() else None)
    if mode == 'load':
        for name, donor in shared.items():
            member = edge.getmember(donor)
            if not member.isfile():
                raise ValueError('缺少公共层')
            copy = tarfile.TarInfo(name)
            copy.size = member.size
            target.addfile(copy, edge.extractfile(member))


if __name__ == '__main__':
    mode, source_path, edge_path, target_path = sys.argv[1:]
    if mode not in ('pack', 'load'):
        sys.exit('仅支持 pack 或 load')
    with tarfile.open(source_path) as src, tarfile.open(edge_path) as base, tarfile.open(target_path, 'w') as out:
        transfer(mode, src, base, out)
