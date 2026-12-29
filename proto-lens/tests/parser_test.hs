-- | Unit and property tests for our custom parsing monad.
module Main (main) where

import Control.Monad (replicateM_)
import qualified Data.ByteString as B
import Data.Either (isLeft)

import Test.QuickCheck
import Test.Tasty (defaultMain, testGroup, TestTree)
import Test.Tasty.QuickCheck (testProperty)

import Data.ProtoLens.Encoding.Bytes
import Data.ProtoLens.Encoding.Parser

main :: IO ()
main = defaultMain $ testGroup "tests"
    [ testGroup "Parser" testParser
    , testGroup "getWord8" testGetWord8
    , testGroup "getBytes" testGetBytes
    , testGroup "getWord32le" testGetWord32le
    , testGroup "failure" testFailure
    , testGroup "isolate" testIsolate
    , testGroup "skipBytes" testSkipBytes
    , testGroup "bytesRemaining" testBytesRemaining
    , testGroup "lookAhead" testLookAhead
    ]

testParser :: [TestTree]
testParser =
    -- Test out the Applicative instance by using "traverse" to read the same number of bytes
    -- as in the input.
    -- "traverse (const f) g" runs f once for every element of g.
    [ testProperty "traverse" $ \ws -> runParser (traverse (const getWord8) ws)
                                        (B.pack ws)
                                    === Right ws
    ]

testGetWord8 :: [TestTree]
testGetWord8 =
    [ testProperty "atEnd" $ \ws -> runParser atEnd (B.pack ws) === Right (null ws)
    , testProperty "manyTillEnd"
            $ \ws -> runParser (manyTillEnd getWord8) (B.pack ws) === Right ws
    ]

testGetBytes :: [TestTree]
testGetBytes =
    [ testProperty "many"
            $ \ws -> let
                packed = map B.pack ws
                in runParser (mapM (getBytes . B.length) packed) (B.concat packed)
                    === Right packed
    , testProperty "negative length"
        $ \n ws -> n < 0 ==> counterexampleF isLeft
                                (runParser (getBytes n) $ B.pack ws)
    ]

testGetWord32le :: [TestTree]
testGetWord32le =
    [ testProperty "align"
        $ \ws -> length ws `mod` 4 /= 0 ==>
                    counterexampleF isLeft (runParser (manyTillEnd getWord32le) (B.pack ws))
    , testProperty "manyTillEnd" $ \ws ->
            runParser (manyTillEnd getWord32le) (runBuilder $ foldMap putFixed32 ws)
                === Right ws
    ]

testFailure :: [TestTree]
testFailure =
    [ testProperty "fail-fast" $ \bs ->
        runParser (fail "abcde") (B.pack bs)
            === (Left "abcde" :: Either String ())
    , testProperty "<?>" $ \bs ->
        runParser (fail "abcde" <?> "fghij") (B.pack bs)
            === (Left "fghij: abcde" :: Either String ())
    ]

testIsolate :: [TestTree]
testIsolate =
    [ testProperty "many" $ \bs bs' ->
        runParser ((,) <$> isolate (length bs) (manyTillEnd getWord8) <*>
                        manyTillEnd getWord8)
            (B.pack (bs ++ bs'))
            == Right (bs, bs')
    , testProperty "negative length" $ \n ws ->
        n < 0 ==> counterexampleF isLeft $ runParser (isolate n getWord8) $ B.pack ws
    , testProperty "nested up to defaultRecursionLimit" $ once $
        runParser (nestedIsolate defaultRecursionLimit (return ())) B.empty
            === Right ()
    , testProperty "nested exceeding defaultRecursionLimit" $ once $
        runParser (nestedIsolate (defaultRecursionLimit + 1) (return ())) B.empty
            === Left "isolate: message recursion limit exceeded"
    , testProperty "deeply nested rejected" $ once $
        runParser (nestedIsolate 100000 (return ())) B.empty
            === Left "isolate: message recursion limit exceeded"
    , testProperty "sequential siblings do not accumulate depth" $ once $
        runParser
            (replicateM_ (defaultRecursionLimit * 3) (isolate 0 (return ())))
            B.empty
            === Right ()
    , testProperty "custom recursion limit" $ \(NonNegative k) ->
        let limit = k `mod` 250
        in conjoin
            [ runParserWithRecursionLimit limit (nestedIsolate limit (return ())) B.empty
                === Right ()
            , runParserWithRecursionLimit limit (nestedIsolate (limit + 1) (return ())) B.empty
                === Left "isolate: message recursion limit exceeded"
            ]
    , testProperty "negative recursion limit treated as zero" $ \(Negative limit) ->
        conjoin
            [ runParserWithRecursionLimit limit (return ()) B.empty === Right ()
            , runParserWithRecursionLimit limit (isolate 0 (return ())) B.empty
                === Left "isolate: message recursion limit exceeded"
            ]
    , testProperty "unexpected end of input" $ \(Positive n) ->
        runParser (isolate n (return ())) B.empty
            === Left "isolate: unexpected end of input"
    ]

nestedIsolate :: Int -> Parser a -> Parser a
nestedIsolate 0 p = p
nestedIsolate n p = isolate 0 (nestedIsolate (n - 1) p)

testSkipBytes :: [TestTree]
testSkipBytes =
    [ testProperty "many" $ \bs bs' ->
        runParser (skipBytes (length bs) >> manyTillEnd getWord8)
            (B.pack (bs ++ bs'))
            === Right bs'
    , testProperty "negative length" $ \n ws ->
        n < 0 ==> counterexampleF isLeft $ runParser (skipBytes n) $ B.pack ws
    , testProperty "too long" $ \(Positive n) ws ->
        counterexampleF isLeft $ runParser (skipBytes (length ws + n)) $ B.pack ws
    , testProperty "isolate" $ \bs bs' ->
        counterexampleF isLeft $
            runParser (isolate (length bs) (skipBytes (length bs + 1)))
                (B.pack (bs ++ 0 : bs'))
    ]

testBytesRemaining :: [TestTree]
testBytesRemaining =
    [ testProperty "all" $ \ws ->
        runParser bytesRemaining (B.pack ws) === Right (length ws)
    , testProperty "after getBytes" $ \bs bs' ->
        runParser (getBytes (length bs) >> bytesRemaining) (B.pack (bs ++ bs'))
            === Right (length bs')
    , testProperty "isolate" $ \bs bs' ->
        runParser (isolate (length bs) bytesRemaining) (B.pack (bs ++ bs'))
            === Right (length bs)
    ]

testLookAhead :: [TestTree]
testLookAhead =
    [ testProperty "doesn't consume input" $ \ws ->
        runParser ((,) <$> lookAhead (manyTillEnd getWord8)
                       <*> manyTillEnd getWord8)
            (B.pack ws)
            === Right (ws, ws)
    , testProperty "partial" $ \bs bs' ->
        runParser ((,) <$> lookAhead (getBytes (length bs))
                       <*> manyTillEnd getWord8)
            (B.pack (bs ++ bs'))
            === Right (B.pack bs, bs ++ bs')
    , testProperty "failure" $ \ws ->
        runParser (lookAhead (fail "abcde")) (B.pack ws)
            === (Left "abcde" :: Either String ())
    , testProperty "preserves recursion budget" $ once $
        runParserWithRecursionLimit 5
            (lookAhead (nestedIsolate 5 (return ())) >> nestedIsolate 5 (return ()))
            B.empty
            === Right ()
    , testProperty "enforces recursion budget" $ once $
        runParserWithRecursionLimit 5
            (lookAhead (nestedIsolate 6 (return ())))
            B.empty
            === Left "isolate: message recursion limit exceeded"
    ]

-- Since this is a test, just implement the slow stack-heavy way.
manyTillEnd :: Parser a -> Parser [a]
manyTillEnd p = do
    end <- atEnd
    if end
        then return []
        else do
            x <- p
            xs <- manyTillEnd p
            return $ x : xs

counterexampleF :: (Testable prop, Show a) => (a -> prop) -> a -> Property
counterexampleF f x = counterexample (show x) $ f x
