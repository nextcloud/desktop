/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "cfapitransferchunker.h"

#include <QList>
#include <QTest>

using namespace OCC;

namespace
{

constexpr auto blockSize = CfApiTransferChunker::blockSize;
constexpr auto bigFileSize = qint64(10) * 1024 * 1024 + 123;

QByteArray fileContent(qint64 size)
{
    QByteArray content;
    content.reserve(size);
    for (auto i = qint64(0); i < size; ++i) {
        content.append(static_cast<char>(i % 251));
    }
    return content;
}

/// Feeds @p content in pieces of @p readSize bytes and collects the returned chunks.
QList<CfApiTransferChunker::Chunk> transfer(CfApiTransferChunker &chunker, const QByteArray &content, qint64 readSize)
{
    QList<CfApiTransferChunker::Chunk> chunks;
    for (auto position = qint64(0); position < content.size(); position += readSize) {
        auto chunk = chunker.append(content.mid(position, readSize));
        if (!chunk.data.isEmpty()) {
            chunks.append(chunk);
        }
    }
    return chunks;
}

/// Checks the rules CfExecute() applies to CF_OPERATION_TYPE_TRANSFER_DATA for a file of @p fileSize bytes,
/// and that @p chunks cover exactly @p transferredContent.
void verifyChunks(const QList<CfApiTransferChunker::Chunk> &chunks, const QByteArray &transferredContent, qint64 fileSize)
{
    auto expectedOffset = qint64(0);
    for (const auto &chunk : chunks) {
        QCOMPARE(chunk.offset, expectedOffset);
        QCOMPARE(chunk.offset % blockSize, qint64(0));
        const auto chunkEnd = chunk.offset + chunk.data.size();
        QVERIFY(chunkEnd <= fileSize);
        if (chunkEnd != fileSize) {
            QCOMPARE(chunk.data.size() % blockSize, qint64(0));
        }
        QCOMPARE(chunk.data, transferredContent.mid(chunk.offset, chunk.data.size()));
        expectedOffset = chunkEnd;
    }
    QCOMPARE(expectedOffset, qint64(transferredContent.size()));
}

}

class TestCfApiTransferChunker : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void testWholeFileInOneRead_data()
    {
        QTest::addColumn<qint64>("fileSize");

        QTest::newRow("1 byte") << qint64(1);
        QTest::newRow("one byte less than a block") << blockSize - 1;
        QTest::newRow("one block") << blockSize;
        QTest::newRow("one byte more than a block") << blockSize + 1;
        QTest::newRow("two blocks") << 2 * blockSize;
        QTest::newRow("big") << bigFileSize;
    }

    void testWholeFileInOneRead()
    {
        QFETCH(qint64, fileSize);
        const auto content = fileContent(fileSize);

        CfApiTransferChunker chunker(fileSize);
        const auto chunk = chunker.append(content);

        QCOMPARE(chunk.offset, qint64(0));
        QCOMPARE(chunk.data, content);
        QVERIFY(chunker.isComplete());
        QVERIFY(chunker.append({}).data.isEmpty());
    }

    void testPartialReads_data()
    {
        QTest::addColumn<qint64>("fileSize");
        QTest::addColumn<qint64>("readSize");

        const auto fileSizes = QList<qint64>{1, 2462, blockSize - 1, blockSize, blockSize + 1, 2 * blockSize, 2 * blockSize + 1, bigFileSize};
        const auto readSizes = QList<qint64>{1, 1000, blockSize - 1, blockSize, blockSize + 1, 3 * blockSize + 7, 65536};
        for (const auto fileSize : fileSizes) {
            for (const auto readSize : readSizes) {
                if (fileSize == bigFileSize && readSize < blockSize) {
                    continue;
                }
                QTest::addRow("file %lld, reads of %lld", fileSize, readSize) << fileSize << readSize;
            }
        }
    }

    void testPartialReads()
    {
        QFETCH(qint64, fileSize);
        QFETCH(qint64, readSize);
        const auto content = fileContent(fileSize);

        CfApiTransferChunker chunker(fileSize);
        const auto chunks = transfer(chunker, content, readSize);

        verifyChunks(chunks, content, fileSize);
        QVERIFY(chunker.isComplete());
        QCOMPARE(chunker.receivedSize(), fileSize);
    }

    void testPartialBlockIsHeldBackUntilEndOfFile()
    {
        const auto fileSize = 2 * blockSize + 10;
        const auto content = fileContent(fileSize);
        CfApiTransferChunker chunker(fileSize);

        const auto first = chunker.append(content.left(5000));
        QCOMPARE(first.offset, qint64(0));
        QCOMPARE(first.data, content.left(blockSize));

        QVERIFY(chunker.append(content.mid(5000, 1000)).data.isEmpty());
        QVERIFY(chunker.append({}).data.isEmpty());
        QVERIFY(!chunker.isComplete());

        const auto last = chunker.append(content.mid(6000));
        QCOMPARE(last.offset, blockSize);
        QCOMPARE(last.data, content.mid(blockSize));
        QVERIFY(chunker.isComplete());
    }

    void testSmallFileIsReleasedWithItsLastByte()
    {
        const auto fileSize = qint64(2462);
        const auto content = fileContent(fileSize);
        CfApiTransferChunker chunker(fileSize);

        QVERIFY(chunker.append(content.left(fileSize - 1)).data.isEmpty());
        QVERIFY(!chunker.isComplete());

        const auto chunk = chunker.append(content.right(1));
        QCOMPARE(chunk.offset, qint64(0));
        QCOMPARE(chunk.data, content);
        QVERIFY(chunker.isComplete());
    }

    void testEmptyFile()
    {
        CfApiTransferChunker chunker(0);
        QVERIFY(chunker.isComplete());
        QVERIFY(chunker.append({}).data.isEmpty());
        QVERIFY(chunker.isComplete());
    }

    void testDataBeyondEndOfFileIsNotTransferred_data()
    {
        QTest::addColumn<qint64>("fileSize");

        QTest::newRow("empty file") << qint64(0);
        QTest::newRow("smaller than a block") << blockSize - 1;
        QTest::newRow("one block") << blockSize;
        QTest::newRow("one byte more than a block") << blockSize + 1;
    }

    void testDataBeyondEndOfFileIsNotTransferred()
    {
        QFETCH(qint64, fileSize);
        const auto extraSize = qint64(3);
        const auto content = fileContent(fileSize + extraSize);
        CfApiTransferChunker chunker(fileSize);

        const auto chunks = transfer(chunker, content, blockSize);

        verifyChunks(chunks, content.left(fileSize), fileSize);
        QVERIFY(!chunker.isComplete());
        QCOMPARE(chunker.receivedSize(), fileSize + extraSize);
        QVERIFY(chunker.append(content.right(1)).data.isEmpty());
    }

    void testMissingDataIsNotTransferred_data()
    {
        QTest::addColumn<qint64>("fileSize");
        QTest::addColumn<qint64>("receivedSize");
        QTest::addColumn<qint64>("transferredSize");

        QTest::newRow("nothing received") << qint64(2462) << qint64(0) << qint64(0);
        QTest::newRow("small file, one byte missing") << qint64(2462) << qint64(2461) << qint64(0);
        QTest::newRow("one block of two received") << 2 * blockSize << blockSize << blockSize;
        QTest::newRow("one byte more than a block, one byte missing") << blockSize + 1 << blockSize << blockSize;
        QTest::newRow("big file, last partial block missing") << bigFileSize << bigFileSize - 1 << bigFileSize - bigFileSize % blockSize;
    }

    void testMissingDataIsNotTransferred()
    {
        QFETCH(qint64, fileSize);
        QFETCH(qint64, receivedSize);
        QFETCH(qint64, transferredSize);
        const auto content = fileContent(fileSize);
        CfApiTransferChunker chunker(fileSize);

        const auto chunks = transfer(chunker, content.left(receivedSize), blockSize);

        verifyChunks(chunks, content.left(transferredSize), fileSize);
        QVERIFY(!chunker.isComplete());
        QCOMPARE(chunker.receivedSize(), receivedSize);
    }
};

QTEST_GUILESS_MAIN(TestCfApiTransferChunker)
#include "testcfapitransferchunker.moc"
